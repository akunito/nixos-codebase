# pam_exec, session stack of login (→ sddm) and sshd, ordered just before pam_fscrypt (AINF-628): for a user whose
# home is encrypted, wait while home-lock.sh removes the key (it holds the lock only for that), then append the PAM
# caller ($PPID: sddm-helper, sshd's [priv] monitor, login) as "<pid> <starttime>" to the login marker; home-lock.sh
# defers while that process lives. Anyone else: exit 0 at once. The rule is "optional": this script can never refuse a
# login, it only delays one (bounded at 60 s). ENC_USERS and PATH are set by the wrapper in fscrypt-home.nix.
[ "${PAM_TYPE:-}" = open_session ] || exit 0
user=${PAM_USER:-}
case $user in ''|*[!a-z0-9_-]*) exit 0 ;; esac
case " ${ENC_USERS:-} " in *" $user "*) ;; *) exit 0 ;; esac
rundir=${HOME_LOCK_RUNDIR:-/run/home-lock}
[ -d "$rundir" ] || exit 0
exec 9>>"$rundir/$user.lock" || exit 0
flock -w 60 9 || true
# shellcheck disable=SC2086  # word splitting of the stat fields is the point (globbing off)
s=$(cat "/proc/$PPID/stat" 2>/dev/null) && s=${s##*) } && set -f && set -- $s && set +f
printf '%s %s\n' "$PPID" "${20:-0}" >> "$rundir/$user.login"
exit 0
