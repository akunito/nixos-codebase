# home-lock USER UID HOME — remove the fscrypt key of USER's encrypted home once nothing of USER runs (AINF-628,
# docs/akunito/plans/desk-a-akunito-home-encryption.md 4.1). Run as root by home-lock-<user>.service, started with
# --no-block from ExecStopPost of user@<uid>.service and every 10 min by its timer (which finishes a "Partially").
# PATH and the HOME_LOCK_* variables come from the unit (fscrypt-home.nix); scripts/tests/home-lock-test.sh stubs them.
#
# Serialisation with a login (pam_exec home-lock-login-wait, ordered before pam_fscrypt): the lock file is held only
# around the final re-check + key removal, never during the long waits. The login side takes the same lock (waits
# while a removal runs) and appends "<pid> <starttime>" of the process running that PAM session (sddm-helper, the sshd
# [priv] monitor, login) to $user.login. That process lives from before pam_fscrypt's unlock until the session has
# ended, so while one listed process is alive (same starttime: no PID reuse) the removal defers; this covers the gap
# before pam_systemd registers the session. Only an authenticated login reaches the session stack (an unauthenticated
# ssh client cannot hold the key; audit 2026-12-08), and a short session locks as soon as its PAM process exits.
set -u
user=$1 uid=$2 home=$3
rundir=${HOME_LOCK_RUNDIR:-/run/home-lock}
gcdir=${HOME_LOCK_GCDIR:-/nix/var/nix/gcroots/encrypted-homes}
wait_secs=${HOME_LOCK_WAIT_SECS:-600}
poll=${HOME_LOCK_POLL_SECS:-5}
cmd_secs=${HOME_LOCK_CMD_SECS:-600}
# space-separated absolute commands run once as $user before the lock (@HOME@ = $home; not %h, systemd expands that in
# Environment=); skipped when not executable
user_cmds=${HOME_LOCK_USER_CMDS:-}
# space-separated system units that must be inactive before the lock (they read the home as $user)
wait_units=${HOME_LOCK_WAIT_UNITS:-}

log() { printf 'home-lock %s: %s\n' "$user" "$*"; }
unlocked() { fscrypt status "$home" 2>/dev/null | sed -n 's/^Unlocked: //p'; }
has_session() { [ -n "$(loginctl show-user "$user" -p Sessions --value 2>/dev/null)" ]; }
# field 22 of /proc/PID/stat (start time in ticks since boot), parsed after the last ")" since comm may hold anything
# shellcheck disable=SC2086  # word splitting of the stat fields is the point (globbing off)
proc_start() { local s; s=$(cat "/proc/$1/stat" 2>/dev/null) || return 1; s=${s##*) }; set -f; set -- $s; set +f; printf '%s' "${20:-}"; }
# prints the listed login processes still alive, rewrites the marker with only those (caller holds the lock)
live_logins() {
  local m=$rundir/$user.login p t keep=""
  [ -f "$m" ] || return 0
  while read -r p t _; do
    case $p in ''|*[!0-9]*) continue ;; esac
    [ -n "$t" ] && [ "$(proc_start "$p")" = "$t" ] && keep="$keep$p $t"$'\n'
  done < "$m"
  printf '%s' "$keep" > "$m.new" && mv -f "$m.new" "$m"
  printf '%s' "$keep"
}

attrs=$(lsattr -d "$home" 2>/dev/null) || { log "cannot read the attributes of $home: nothing done"; exit 0; }
case ${attrs%% *} in *E*) ;; *) exit 0 ;; esac   # not encrypted (yet): silent, the timer fires every 10 min
st=$(unlocked)
[ "$st" = No ] && exit 0      # already locked: the timer's normal case, silent
has_session && exit 0         # logged in: silent too (the timer fires every 10 min)

umask 077
mkdir -p "$rundir"
: > "$rundir/$user.locking"   # ExecCondition of the backup/autoupdate jobs refuses to start while this exists
trap 'rm -f "$rundir/$user.locking"' EXIT
log "start (Unlocked: ${st:-?})"

# Steps 3-6 read the home: only when it is fully unlocked. On "Partially" (a retry) paths vanish under a reader, and a
# save sync that loses paths can push them to the hub as deletions.
if [ "$st" = Yes ]; then
  # GC pins (design 4.4): Nix drops an auto root whose target is unreadable, i.e. every one inside a locked home.
  # A pin is replaced, never removed.
  mkdir -p "$gcdir"
  for spec in home-manager:.local/state/nix/profiles/home-manager profile:.local/state/nix/profiles/profile; do
    name=${spec%%:*} link=$home/${spec#*:}
    t=$(readlink -e "$link" 2>/dev/null) || { log "pin $name: $link unresolved, previous pin kept"; continue; }
    case $t in /nix/store/*) ;; *) log "pin $name: $t is not a store path, previous pin kept"; continue ;; esac
    ln -sfn "$t" "$gcdir/$user-$name.new" && mv -fT "$gcdir/$user-$name.new" "$gcdir/$user-$name" && log "pinned $name -> $t"
  done
  for c in $user_cmds; do
    c=${c//@HOME@/$home}
    [ -x "$c" ] || continue
    t0=$(date +%s)
    systemd-run --quiet --wait --collect --uid="$user" -p RuntimeMaxSec="$cmd_secs" -p Nice=10 "$c"
    log "$c as $user: exit $? after $(( $(date +%s) - t0 ))s"
  done
fi

deadline=$(( $(date +%s) + wait_secs ))
while :; do
  busy=""
  for u in $wait_units; do
    case $(systemctl show -p ActiveState --value "$u" 2>/dev/null) in active|activating|deactivating|reloading) busy="$busy $u" ;; esac
  done
  pids=$(pgrep -u "$uid" | tr '\n' ' ')
  [ -z "$busy" ] && [ -z "$pids" ] && break
  if has_session; then log "a session started while waiting: not locking"; exit 0; fi
  if [ "$(date +%s)" -ge "$deadline" ]; then
    log "still busy after ${wait_secs}s:${busy} pids: ${pids:-none}; the timer retries"
    pgrep -a -u "$uid"
    exit 0
  fi
  sleep "$poll"
done

exec 9>>"$rundir/$user.lock"
# Bounded by the unit's TimeoutStartSec. Known gap (accepted): a second session ending during the wait merges its
# ExecStopPost start into this running job, so its user commands (save sync) and the GC re-pin are not run again.
while :; do
  flock -w 30 9 || { log "could not take $rundir/$user.lock: not locking now, the timer retries"; exit 0; }
  if has_session; then log "a session started: not locking"; exit 0; fi
  pids=$(pgrep -u "$uid" | tr '\n' ' ')
  if [ -n "$pids" ]; then log "processes of $user appeared (${pids% }): not locking, the timer retries"; exit 0; fi
  live=$(live_logins)
  [ -n "$live" ] || break
  log "a login of $user is in progress (pid ${live%% *}): re-checking in ${poll}s"
  flock -u 9
  sleep "$poll"
done
out=$(fscrypt lock --all-users "$home" 2>&1) || log "fscrypt lock: $out"
st=$(unlocked)
log "done, Unlocked: ${st:-?}"
[ "$st" = No ] || { log "left for the timer; processes of $user:"; pgrep -a -u "$uid"; }
exit 0
