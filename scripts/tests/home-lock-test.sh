#!/usr/bin/env bash
# Test of system/security/home-lock.sh, home-lock-login-wait.sh and the unlockedCheck ExecCondition (AINF-628).
# STUBBED: lsattr, fscrypt, loginctl, systemctl, pgrep, systemd-run (driven by files in the work dir). REAL: flock, stat,
# readlink, ln/mv, date, sleep, and the lock-file serialisation between the two scripts. The unlockedCheck script is the
# one nix builds for DESK_A (`nix build git+file://<repo>#…`), with only its PATH line pointed at the stubs.
# Nothing here touches a real home, fscrypt key or session. Usage: bash scripts/tests/home-lock-test.sh [workdir]
# shellcheck disable=SC2016,SC2034  # stub bodies are single-quoted; t0/t1/rc are read inside eval'd checks
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
lock_sh=$here/system/security/home-lock.sh
wait_sh=$here/system/security/home-lock-login-wait.sh
W=${1:-$(mktemp -d)}
mkdir -p "$W"
fails=0 passes=0
ok() { passes=$((passes + 1)); echo "ok   $*"; }
ko() { fails=$((fails + 1)); echo "FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else ko "$1  [$2]"; echo "---- log:"; cat "$W/out" 2>/dev/null; echo "---- calls:"; cat "$W/st/calls" 2>/dev/null; echo "----"; fi; }

stub=$W/stub; mkdir -p "$stub"
mk() { printf '#!%s\n%s\n' "$(command -v bash)" "$2" > "$stub/$1"; chmod +x "$stub/$1"; }
# shellcheck disable=SC2154
{
mk lsattr      'echo "$(cat "$ST/attr") $2"'
mk fscrypt     'case $1 in
  status) echo "\"$2\" is encrypted with fscrypt."; echo; echo "Unlocked: $(cat "$ST/unlocked")" ;;
  lock) echo "lock $*" >> "$ST/calls"; [ -e "$ST/locking_seen_at_lock" ] || { [ -e "$RUND/u.locking" ] && : > "$ST/locking_seen_at_lock"; }
        cp "$ST/after_lock" "$ST/unlocked"; [ "$(cat "$ST/unlocked")" = No ] ;;
esac'
# sessions appear from the Nth call of loginctl on (sess_from; 0 = never)
mk loginctl    'n=$(( $(cat "$ST/lc_n" 2>/dev/null || echo 0) + 1 )); echo $n > "$ST/lc_n"
f=$(cat "$ST/sess_from"); [ "$f" -gt 0 ] && [ "$n" -ge "$f" ] && echo "c7"; exit 0'
# a unit stays active for unit_polls calls
mk systemctl   'u=$5; c=$(cat "$ST/unit_polls" 2>/dev/null || echo 0)
[ -e "$RUND/u.locking" ] && : > "$ST/locking_seen_in_wait"
if [ "$c" -gt 0 ]; then echo $((c - 1)) > "$ST/unit_polls"; echo active; else echo inactive; fi'
# user processes for pid_polls calls (forever when "inf")
mk pgrep       'c=$(cat "$ST/pid_polls" 2>/dev/null || echo 0)
[ "$1" = -a ] && { echo "4242 stray"; exit 0; }
n=$(( $(cat "$ST/pg_n" 2>/dev/null || echo 0) + 1 )); echo $n > "$ST/pg_n"
f=$(cat "$ST/pid_from" 2>/dev/null || echo 0); [ "$f" -gt 0 ] && [ "$n" -ge "$f" ] && { echo 4343; exit 0; }
[ "$c" = inf ] && { echo 4242; exit 0; }
if [ "$c" -gt 0 ]; then echo $((c - 1)) > "$ST/pid_polls"; echo 4242; exit 0; fi; exit 1'
mk systemd-run 'echo "run $*" >> "$ST/calls"; exit 0'
}

store_dir=$(dirname "$(dirname "$(readlink -f "$(command -v bash)")")")
reset() { # attr unlocked after_lock sess_from
  rm -rf "${W:?}/st" "${W:?}/run" "${W:?}/gc" "${W:?}/home"; mkdir -p "$W/st" "$W/run" "$W/gc" "$W/home/.local/state/nix/profiles" "$W/home/bin"
  echo "$1" > "$W/st/attr"; echo "$2" > "$W/st/unlocked"; echo "$3" > "$W/st/after_lock"; echo "$4" > "$W/st/sess_from"
  ln -s "$store_dir" "$W/home/.local/state/nix/profiles/home-manager"
  ln -s "$W/home/bin" "$W/home/.local/state/nix/profiles/profile"   # not a store path: must not be pinned
  : > "$W/home/bin/sync"; chmod +x "$W/home/bin/sync"
}
run_lock() { # extra env assignments as args
  env -i PATH="$stub:$PATH" ST="$W/st" RUND="$W/run" HOME_LOCK_RUNDIR="$W/run" HOME_LOCK_GCDIR="$W/gc" HOME_LOCK_POLL_SECS=0 \
    HOME_LOCK_USER_CMDS="@HOME@/bin/sync @HOME@/bin/missing" HOME_LOCK_WAIT_UNITS="home_backup_u.service" "$@" \
    bash "$lock_sh" u 4242 "$W/home" > "$W/out" 2>&1
}
locked_called() { grep -q "^lock lock --all-users $W/home\$" "$W/st/calls" 2>/dev/null; }

reset "--------------------- " Yes No 0; run_lock
check "not encrypted: silent, nothing done" '! locked_called && [ ! -s "$W/out" ] && [ ! -e "$W/run/u.locking" ]'

reset "----------------E---- " No No 0; run_lock
check "already locked: silent, nothing done" '! locked_called && [ ! -s "$W/out" ] && [ ! -e "$W/run/u.locking" ]'

reset "----------------E---- " Yes No 1; run_lock
check "session at start: silent, nothing done" '! locked_called && [ ! -s "$W/out" ] && [ ! -e "$W/run/u.locking" ] && [ -z "$(ls "$W/gc")" ]'

reset "----------------E---- " Yes No 0; echo 2 > "$W/st/unit_polls"; echo 2 > "$W/st/pid_polls"; run_lock
check "normal: key removed" 'locked_called && grep -q "done, Unlocked: No" "$W/out"'
check "normal: HM generation pinned, non-store profile not pinned" '[ "$(readlink "$W/gc/u-home-manager")" = "$store_dir" ] && [ ! -e "$W/gc/u-profile" ] && grep -q "not a store path" "$W/out"'
check "normal: user command run as the user with @HOME@ expanded, missing one skipped" 'grep -q "^run .*--uid=u .*$W/home/bin/sync\$" "$W/st/calls" && ! grep -q missing "$W/st/calls"'
check "normal: waited for the unit and the processes (.locking present meanwhile and at the removal)" '[ -e "$W/st/locking_seen_in_wait" ] && [ -e "$W/st/locking_seen_at_lock" ] && [ "$(cat "$W/st/unit_polls")" = 0 ]'
check "normal: .locking removed at exit" '[ ! -e "$W/run/u.locking" ]'

reset "----------------E---- " Yes No 0; mkdir -p "$W/gc"; ln -s /nix/store/old-gen "$W/gc/u-profile"; run_lock
check "pin replaced never removed: old profile pin kept when the new target is not a store path" '[ "$(readlink "$W/gc/u-profile")" = /nix/store/old-gen ]'

reset "----------------E---- " Yes No 3; echo inf > "$W/st/pid_polls"; run_lock
check "session starts while waiting: not locking" '! locked_called && grep -q "a session started while waiting" "$W/out" && [ ! -e "$W/run/u.locking" ]'

reset "----------------E---- " Yes No 0; echo inf > "$W/st/pid_polls"; run_lock HOME_LOCK_WAIT_SECS=0
check "processes never leave: no lock, PIDs logged for the timer" '! locked_called && grep -q "still busy after 0s" "$W/out" && grep -q "4242 stray" "$W/out"'

# loginctl calls: 1 = start check, 2 = in the wait loop? no: the loop calls it only while busy. Here not busy → 2 = final re-check
reset "----------------E---- " Yes No 2; run_lock
check "session appears just before the removal: not locking" '! locked_called && grep -q "a session started: not locking" "$W/out"'

# login marker = "<pid> <starttime>" lines of PAM callers (home-lock-login-wait.sh). A real background process stands in
# for sddm-helper / sshd [priv] / login. loginctl and plain pgrep calls: 1 = start / wait loop, 2 = first pass under the
# lock, 3 = pass after one poll.
# shellcheck disable=SC2086  # word splitting of the stat fields is the point (globbing off)
pstart() { local x; x=$(cat "/proc/$1/stat") && x=${x##*) } && set -f && set -- $x && set +f && printf '%s' "${20}"; }
reset "----------------E---- " Yes No 0; sleep 0 & dead=$!; wait "$dead"; echo "$dead 12345" > "$W/run/u.login"; run_lock
check "marker of a login whose process has exited (short session over): locks at once, marker pruned" 'locked_called && ! grep -q "in progress" "$W/out" && [ ! -s "$W/run/u.login" ]'
reset "----------------E---- " Yes No 0; sleep 2 & lp=$!; echo "$lp $(pstart "$lp")" > "$W/run/u.login"
t0=$(date +%s); run_lock HOME_LOCK_POLL_SECS=1; t1=$(date +%s); wait "$lp"
check "PAM process of a login still alive, no session: waits while it lives, then locks" 'grep -q "a login of u is in progress (pid $lp)" "$W/out" && [ $((t1 - t0)) -ge 1 ] && locked_called'
reset "----------------E---- " Yes No 3; sleep 3 & lp=$!; echo "$lp $(pstart "$lp")" > "$W/run/u.login"; run_lock HOME_LOCK_POLL_SECS=1; kill "$lp" 2>/dev/null; wait "$lp" 2>/dev/null
check "login in progress, its session registers meanwhile: not locking" 'grep -q "in progress" "$W/out" && ! locked_called && grep -q "a session started: not locking" "$W/out"'
reset "----------------E---- " Yes No 0; echo 3 > "$W/st/pid_from"; sleep 3 & lp=$!; echo "$lp $(pstart "$lp")" > "$W/run/u.login"; run_lock HOME_LOCK_POLL_SECS=1; kill "$lp" 2>/dev/null; wait "$lp" 2>/dev/null
check "login in progress, a process of the user appears meanwhile: not locking, left for the timer" 'grep -q "in progress" "$W/out" && ! locked_called && grep -q "processes of u appeared (4343)" "$W/out"'
reset "----------------E---- " Yes No 0; sleep 2 & lp=$!; echo "$lp 1" > "$W/run/u.login"; run_lock; kill "$lp" 2>/dev/null; wait "$lp" 2>/dev/null
check "PID alive but another start time (PID reused): not a login, locks" 'locked_called && ! grep -q "in progress" "$W/out"'
reset "----------------E---- " Yes No 0; sleep 0 & dead=$!; wait "$dead"; sleep 3 & lp=$!
printf '%s 1\n%s %s\nbogus line\n' "$dead" "$lp" "$(pstart "$lp")" > "$W/run/u.login"
( sleep 0.5; exec 9>>"$W/run/u.lock"; flock -w 1 9 && : > "$W/st/login_got_lock" ) &
run_lock HOME_LOCK_POLL_SECS=1; wait
check "two logins listed, one alive: waits for it; the lock file is free meanwhile; dead and bogus lines pruned" 'grep -q "in progress (pid $lp)" "$W/out" && locked_called && [ -e "$W/st/login_got_lock" ] && [ ! -s "$W/run/u.login" ]'
reset "----------------E---- " Yes No 0; touch "$W/run/u.login"; run_lock
check "old empty marker (no PID lines): locks" 'locked_called'

reset "----------------E---- " "Partially (incompletely locked)" No 0; run_lock
check "Partially at start (retry): no pins, no user commands, but the key removal is retried" 'locked_called && [ -z "$(ls "$W/gc")" ] && ! grep -q "^run " "$W/st/calls"'

reset "----------------E---- " Yes "Partially (incompletely locked)" 0; run_lock
check "still Partially after the removal: left for the timer" 'locked_called && grep -q "left for the timer" "$W/out"'

# real flock between the two scripts: a login holds the lock for 2 s and lists itself → the removal waits for the lock,
# then defers on that live PAM process until the session shows
reset "----------------E---- " Yes No 3
( exec 9>>"$W/run/u.lock"; flock 9; echo "$BASHPID $(pstart "$BASHPID")" >> "$W/run/u.login"; sleep 2; exec 9>&-; sleep 2 ) & holder=$!
sleep 0.5; t0=$(date +%s); run_lock HOME_LOCK_POLL_SECS=1; t1=$(date +%s); kill "$holder" 2>/dev/null; wait
check "removal waits for a login holding the lock, then defers on its live PAM process until the session shows" '[ $((t1 - t0)) -ge 1 ] && ! locked_called && grep -q "in progress" "$W/out" && grep -q "a session started: not locking" "$W/out"'

# login side
lw() { env -i PATH="$PATH" ENC_USERS="u other" HOME_LOCK_RUNDIR="$W/run" "$@" bash "$wait_sh"; }
reset "----------------E---- " Yes No 0
lw PAM_TYPE=open_session PAM_USER=aga; check "login wait: other user exits at once, no files" '[ ! -e "$W/run/aga.lock" ] && [ ! -e "$W/run/aga.login" ]'
lw PAM_TYPE=close_session PAM_USER=u; check "login wait: close_session does nothing" '[ ! -e "$W/run/u.login" ]'
lw PAM_TYPE=open_session PAM_USER='u/../x'; check "login wait: odd user name ignored" '[ -z "$(ls "$W/run")" ]'
lw PAM_TYPE=open_session PAM_USER=u; check "login wait: encrypted user appends its PAM caller as <pid> <starttime>" 'grep -qx "$$ $(pstart $$)" "$W/run/u.login"'
lw PAM_TYPE=open_session PAM_USER=u; check "login wait: a second login appends, never overwrites" '[ "$(grep -c . "$W/run/u.login")" = 2 ]'
rm -rf "$W/run"; lw PAM_TYPE=open_session PAM_USER=u; rc=$?
check "login wait: no /run/home-lock → exit 0, nothing created" '[ "$rc" = 0 ] && [ ! -e "$W/run" ]'
mkdir -p "$W/run"; ( exec 9>>"$W/run/u.lock"; flock 9; sleep 2 ) &
sleep 0.5; t0=$(date +%s); lw PAM_TYPE=open_session PAM_USER=u; rc=$?; t1=$(date +%s); wait
check "login wait: waits while the removal holds the lock, exit 0" '[ "$rc" = 0 ] && [ $((t1 - t0)) -ge 1 ] && [ -e "$W/run/u.login" ]'

# unlockedCheck as built for DESK_A (ExecCondition of home_backup_<user> / steam-shared-autoupdate-<user>)
uc=$(nix build --no-link --print-out-paths --no-write-lock-file "git+file://$here#nixosConfigurations.DESK_A.config.systemd.units.\"home-lock-fscrypttest.service\".unit" 2>/dev/null | tail -n1)
lock_bin=$(sed -n 's/^ExecStart=\([^ ]*\) .*/\1/p' "$uc/home-lock-fscrypttest.service" 2>/dev/null)
# --impure only for the import of the lib file (plain file read, nothing copied into the store)
ucdrv=$(nix eval --impure --raw --no-write-lock-file "git+file://$here#nixosConfigurations.DESK_A" --apply 'c: (import '"$here"'/system/security/fscrypt-home-lib.nix { inherit (c) pkgs; systemSettings = { fscryptEnable = true; }; }).unlockedCheck.drvPath' 2>/dev/null)
ucheck=$( [ -n "$ucdrv" ] && nix build --no-link --print-out-paths "$ucdrv^out" 2>/dev/null)
if [ -n "$ucheck" ]; then
  sed "s|^export PATH=.*|export PATH=\"$stub:\$PATH\"|" "$ucheck" > "$W/uc.sh"
  ucr() { env -i PATH="$PATH" ST="$W/st" bash "$W/uc.sh" u "$W/home" > /dev/null; echo $?; }
  reset "----------------E---- " Yes No 0; check "unlockedCheck: Yes → 0" '[ "$(ucr)" = 0 ]'
  reset "--------------------- " No No 0; check "unlockedCheck: not encrypted → 0" '[ "$(ucr)" = 0 ]'
  reset "----------------E---- " No No 0; check "unlockedCheck: locked → 1" '[ "$(ucr)" = 1 ]'
  reset "----------------E---- " "Partially (incompletely locked)" No 0; check "unlockedCheck: Partially → 1" '[ "$(ucr)" = 1 ]'
  # .locking is checked at the fixed /run/home-lock path; only the negative case can be shown without root
  [ -e /run/home-lock/u.locking ] && ko "a real /run/home-lock/u.locking exists"
else ko "could not build unlockedCheck"; fi
if [ -n "$lock_bin" ] && grep -q "unset HOME_LOCK_RUNDIR HOME_LOCK_GCDIR" "$lock_bin"; then ok "built home-lock wrapper pins its dirs (no HOME_LOCK_RUNDIR/GCDIR from outside)"; else ko "built home-lock wrapper: $lock_bin"; fi

echo "passed $passes, failed $fails"
[ "$fails" = 0 ] && [ -z "${1:-}" ] && rm -rf "$W"
[ "$fails" = 0 ]
