# realme-check [--purpose TEXT] [--lease PROJECT [--ttl MIN] [--wait SECS | --token T] | --release PROJECT [--token T]
#   | --force-release [--lease PROJECT] | --status] [--no-notify] [--no-fix]   (--hold = --lease)
# Is the Realme ready for an automated test (AINF-703)? Ready = the adb server runs, `adb -s RC_SERIAL` lists it as
# `device` (authorized), the screen is awake and not on the keyguard, and Edge Canary's DevTools socket
# `@chrome_devtools_remote` exists (no pid suffix in Edge Canary; `chrome_devtools_remote_<pid>` is Chrome —
# docs/akunito/hardware/android-phones-adb.md).
# Not ready -> one line on stdout, `diego-notify --urgent` naming the purpose and the condition, exit 1. Every adb call
# is non-fatal (timeout 15 s): a failing or hanging adb ends in that same not-ready path, never in a silent errexit.
# Fixes it tries itself (unless --no-fix): KEYCODE_WAKEUP for a dark screen, `wm dismiss-keyguard` (works only without a
# secure lock), launching Edge Canary for a missing socket. Never `adb kill-server` and never starts a server: either
# drops every other session's forward/reverse (the babybuddy one, measured 2026-11-24).
# Device lease: one caller at a time drives the phone (two break each other's adb forwards and CDP sessions).
# File /run/user/UID/realme-check/hold.SERIAL (RC_HOLD_DIR overrides it only with RC_TEST=1, for the tests; no /tmp
# fallback: a missing dir fails loudly), one line `PROJECT UNTIL PID:STARTTIME SESSION SINCE TOKEN`, under flock on lock.SERIAL.
# It lives on the phone's USB host (DESK): only there can realme-check run (exit 3 elsewhere), so one local file is
# exclusive. Not test-host's VPS store: those host leases are advisory and shared.
# --lease P (no token) takes a NEW lease: reserved BEFORE any check touches it, with a fresh random TOKEN printed.
# --lease P --token T (or RC_TOKEN) only renews an existing live record of P with that token; a free slot or another
# token -> exit 2 "your lease was released or expired; take a new one with --lease". --release P needs the token too.
# Measured 2026-12-14: subagents share their parent's CLAUDE_PID and CLAUDE_CODE_SESSION_ID, so neither tells two
# callers apart; the token does. A live P without the matching token is refused (exit 2) whatever the session. A
# record without a token (the first version's) is renewed/released only by a caller without a token. --ttl minutes
# (default 120, at most 240). A failing check drops a reservation this run created; a renewal is kept. Holder pid =
# RC_HOLDER_PID, default $CLAUDE_PID (the claude process), with its /proc start time: gone or reused = stale = free;
# no pid (over ssh CLAUDE_PID is not forwarded) = TTL only. Another live lease -> exit 2 "held by <project>", Diego
# notified (not urgent; diego-notify dedupes). --wait SECS (only with --lease) sleeps RC_WAIT_POLL s (default 5, lock
# released) until free; no FIFO order: whoever polls first after the release wins; the timeout ends in exit 2.
# A plain check (no --lease) while someone holds the phone runs read-only (no wake, no unlock, no Edge launch) and
# exits 2 "held by P", naming the phone's state, silently (no notification). --force-release is for Diego or another
# human only (an agent that lost its token asks Diego): it drops any live lease, appends who did it to forced.log and
# notifies Diego; with --lease P it reserves the phone for P in the same locked step and prints the new token.
# --status prints the holder (exit 0 free, 2 held).
# Legacy file hold (before 2026-12-14, no serial) is still honoured when hold.SERIAL does not exist.
# Exit: 0 ready (--status: free), 1 not ready or the lease dir unusable (Diego notified), 2 held by another caller
#   (Diego notified on a --lease refusal or timeout; --status, a refused renew/release and a plain check: silent), 3 wrong machine (the phone is on RC_HOST_PROFILE's USB),
#   5 lease file locked by another realme-check for 10 s (retry), 64 usage.
# adb = RC_ADB (default /run/current-system/sw/bin/adb, the same pkgs.android-tools as adb-server.service,
# system/app/adb.nix), else PATH. Measured 2026-12-14 on DESK: server 35.0.2 (unit), ~/.nix-profile client 37.0.0p1;
# both say "Android Debug Bridge version 1.0.41" and the 37 client did NOT restart the 35 server (pid unchanged since
# 2026-12-09) — the same package is used anyway so a future protocol bump cannot kill the server under other sessions.
# Config (env): TA_SELF, RC_HOST_PROFILE (DESK), RC_SERIAL (603a358f), RC_EDGE_PKG, RC_SOCKET, RC_HOLD_DIR + RC_TEST=1 (tests), RC_ADB,
#   RC_ADB_TIMEOUT (15 s), RC_WAIT_POLL (5 s), RC_TOKEN, RC_HOLDER_PID (default CLAUDE_PID), CLAUDE_CODE_SESSION_ID.
set -u
usage() { echo "usage: realme-check [--purpose TEXT] [--lease PROJECT [--ttl MIN] [--wait SECS] | --release PROJECT | --force-release | --status] [--token T] [--no-notify] [--no-fix]" >&2; exit 64; }
purpose="" hold="" release="" status=0 force=0 wait=0 ttl=120 notify=1 fix=1 token=${RC_TOKEN:-}
while [ $# -gt 0 ]; do
  case $1 in
    --purpose) [ $# -ge 2 ] || usage; purpose=$2; shift 2 ;;
    --lease | --hold) [ $# -ge 2 ] || usage; hold=$2; shift 2 ;;
    --release) [ $# -ge 2 ] || usage; release=$2; shift 2 ;;
    --force-release) force=1; shift ;;
    --status) status=1; shift ;;
    --wait) [ $# -ge 2 ] || usage; wait=$2; shift 2 ;;
    --ttl) [ $# -ge 2 ] || usage; ttl=$2; shift 2 ;;
    --token) [ $# -ge 2 ] || usage; token=$2; shift 2 ;;
    --no-notify) notify=0; shift ;;
    --no-fix) fix=0; shift ;;
    -h | --help) usage ;;
    *) echo "realme-check: unknown argument $1" >&2; usage ;;
  esac
done
# a leading 0 would be octal in $(( ))
case $ttl in '' | *[!0-9]* | 0*) usage ;; esac
[ "${#ttl}" -le 3 ] && [ "$ttl" -le 240 ] || { echo "realme-check: --ttl is at most 240 min (renew instead)" >&2; exit 64; }
case $wait in 0) ;; '' | *[!0-9]* | 0*) usage ;; esac
case $token in *[!0-9a-f]*) echo "realme-check: a token is lowercase hex, as printed by --lease" >&2; exit 64 ;; esac
if [ -n "$token" ] && { [ "${#token}" -lt 16 ] || [ "${#token}" -gt 64 ]; }; then
  echo "realme-check: a token is 16..64 hex characters, as printed by --lease" >&2; exit 64
fi
poll=${RC_WAIT_POLL:-5}
case $poll in '' | *[!0-9]* | 0*) poll=5 ;; esac
for p in "$hold" "$release"; do
  case $p in *[!A-Za-z0-9._-]*) echo "realme-check: project names are [A-Za-z0-9._-]" >&2; exit 64 ;; esac
done
modes=$((status + force))
for m in "$hold" "$release"; do [ -z "$m" ] || modes=$((modes + 1)); done
# --force-release --lease P is the one combination
[ "$modes" -le 1 ] || { [ "$modes" = 2 ] && [ "$force" = 1 ] && [ -n "$hold" ]; } || usage
if [ "$wait" != 0 ] && [ -z "$hold" ]; then echo "realme-check: --wait needs --lease" >&2; exit 64; fi
# a renewal never waits (it renews its own record or fails); force takes the phone at once and mints a fresh token
if [ "$wait" != 0 ] && [ -n "$token" ]; then echo "realme-check: --wait is for a new lease, not a renewal (--token)" >&2; exit 64; fi
if [ "$force" = 1 ] && { [ "$wait" != 0 ] || [ -n "$token" ]; }; then usage; fi
self=${TA_SELF:-unknown}
phost=${RC_HOST_PROFILE:-DESK}
serial=${RC_SERIAL:-603a358f}
case $serial in '' | *[!A-Za-z0-9._:-]*) echo "realme-check: bad RC_SERIAL '$serial'" >&2; exit 64 ;; esac
pkg=${RC_EDGE_PKG:-com.microsoft.emmx.canary}
sock=${RC_SOCKET:-chrome_devtools_remote}
hdir=/run/user/$(id -u)/realme-check
if [ "${RC_TEST:-}" = 1 ] && [ -n "${RC_HOLD_DIR:-}" ]; then hdir=$RC_HOLD_DIR; fi
hf=$hdir/hold.$serial

if [ "$self" != "$phost" ]; then
  echo "realme-check: the Realme is on ${phost}'s USB, not on $self: run Android tests on $phost (test-host pick --need android)"
  exit 3
fi

lock() { flock -w 10 9 || { echo "realme-check: the lease file is locked by another realme-check for 10 s, retry"; exit 5; }; }
starttime() { # starttime PID -> field 22 of /proc/PID/stat (clock ticks since boot): tells a reused pid apart
  local s
  s=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  s=${s##*) }
  # shellcheck disable=SC2086 # split on purpose: fields 3.. of stat; field 22 = $20
  set -- $s
  [ $# -ge 20 ] || return 1
  echo "${20}"
}
alive() { # alive PID:START -> 1 when that process is gone or the pid was reused; anything else = not judged (TTL decides)
  case $1 in *:*) ;; *) return 0 ;; esac
  local p=${1%%:*} st
  case $p in '' | *[!0-9]*) return 0 ;; esac
  st=$(starttime "$p") || return 1
  [ "$st" = "${1#*:}" ]
}
holder="" until=0 hpid="" hsess="" hsince="" htok="" stale="" src=""
sess=${CLAUDE_CODE_SESSION_ID:-}
sess=${sess//[!A-Za-z0-9-]/}
sess=${sess:0:36}
mine() { # mine LABEL -> the live lease is LABEL's and this caller has its token (a record without one: a caller without)
  [ -n "$1" ] && [ "$holder" = "$1" ] || return 1
  [ "$htok" = "$token" ]
}
read_holder() { # sets holder (empty = free), until, hpid, hsess, hsince, htok, stale, src (file read)
  holder="" until=0 hpid="" hsess="" hsince="" htok="" stale="" src=$hf
  [ -f "$src" ] || src=$hdir/hold
  if [ -f "$src" ]; then read -r holder until hpid hsess hsince htok _ < "$src" || true; fi
  case $until in '' | *[!0-9]*) until=0 ;; esac
  if [ "$until" -le "$(date +%s)" ]; then holder=""
  elif [ -n "$holder" ] && [ -n "$hpid" ] && ! alive "$hpid"; then stale="$holder (pid ${hpid%%:*} gone)"; holder=""
  fi
}
hhmm() { date -d "@$1" +%H:%M; }
describe() { # the live holder in one phrase (never the token)
  printf 'held by %s until %s' "$holder" "$(hhmm "$until")"
  case $hsince in '' | *[!0-9]*) ;; *) printf ' (since %s' "$(hhmm "$hsince")"; printf ', pid %s, session %s)' "${hpid%%:*}" "${hsess:--}" ;; esac
}
busy_note() { # busy_note TEXT: the non-urgent "phone busy" notification
  if [ "$notify" = 1 ]; then diego-notify "Realme ocupado" "${purpose:+$purpose: }$1" >&2 || true; fi
}
held_exit() { # another caller's lease is live: exit 2
  flock -u 9
  msg="$(describe)${waited:+ after waiting $wait s} — another session is testing on the phone"
  [ "$holder" != "$hold" ] || msg="$msg (the label $hold is live under another token: pick your own label, or renew with --token T)"
  echo "realme-check: NOT AVAILABLE — $msg"
  busy_note "$msg"
  exit 2
}

created=0 mytoken="" heldby="" waited="" forced=""
forced_say() { # after the lock is released: the forced line and Diego's notification
  [ -n "$forced" ] || return 0
  echo "realme-check: $forced"
  if [ "$notify" = 1 ]; then diego-notify "Realme lease forzado" "$forced" >&2 || true; fi
  forced=""
}
fail() {
  forced_say
  if [ -n "$heldby" ]; then # read-only check under another caller's lease: silent, the holder owns the phone's state
    echo "realme-check: NOT AVAILABLE — $heldby; phone (read-only check): $1"
    exit 2
  fi
  echo "realme-check: NOT READY — $1"
  if [ "$created" = 1 ]; then
    # drop the reservation this run made. Not lock(): its exit 5 would skip the drop; without the lock the token check
    # still spares any other lease (a renewal is never dropped: created=0)
    flock -w 10 9 || echo "realme-check: lease file locked for 10 s, dropping the reservation anyway (token-checked)"
    read_holder
    if [ "$holder" = "$hold" ] && [ "$htok" = "$mytoken" ] && [ "$src" = "$hf" ]; then rm -f "$hf"; fi
    flock -u 9 || true
  fi
  if [ "$notify" = 1 ]; then
    diego-notify --urgent "Realme no disponible para tests" "${purpose:+$purpose: }$1" >&2 || true
  fi
  exit 1
}

if ! mkdir -p "$hdir" 2>/dev/null; then fail "the lease directory $hdir cannot be created"; fi
if ! { exec 9>>"$hdir/lock.$serial"; } 2>/dev/null; then fail "the lease lock $hdir/lock.$serial cannot be opened"; fi

deadline=$(($(date +%s) + wait))
while :; do
  lock
  read_holder
  if [ "$force" = 1 ]; then
    if [ -n "$holder" ]; then
      by="$(id -un)@$self"
      [ -z "${SSH_CONNECTION:-}" ] || by="$by over ssh from ${SSH_CONNECTION%% *}"
      [ -z "$sess" ] || by="$by, session $sess"
      forced="$(date '+%F %T') $serial: lease of $holder (pid ${hpid%%:*}, session ${hsess:--}) force-released by $by${hold:+ for $hold}"
      rm -f "$src"
      printf '%s\n' "$forced" >> "$hdir/forced.log" 2>/dev/null || echo "realme-check: could not append to $hdir/forced.log" >&2
      holder=""
    fi
    if [ -z "$hold" ]; then
      flock -u 9
      [ -n "$forced" ] || echo "realme-check: $serial has no live lease${stale:+ (stale lease of $stale)}"
      forced_say
      exit 0
    fi
    break # --force-release --lease P: the new lease is written below under this same lock
  fi
  if [ -n "$release" ]; then
    flock -u 9
    if mine "$release"; then rm -f "$src"; echo "realme-check: hold of $release released"; exit 0; fi
    if [ "$holder" = "$release" ]; then
      echo "realme-check: $release is live under another token, not released (pass --token T from its --lease, or ask Diego)"
      exit 2
    fi
    echo "realme-check: $release holds nothing${holder:+ (holder: $holder)}"
    exit 0
  fi
  if [ "$status" = 1 ]; then
    flock -u 9
    if [ -n "$holder" ]; then echo "realme-check: $serial $(describe)"; exit 2; fi
    echo "realme-check: $serial free${stale:+ (stale lease of $stale)}"; exit 0
  fi
  if [ -z "$hold" ]; then # plain check: read-only while someone holds the phone
    if [ -n "$holder" ]; then heldby=$(describe); fix=0; fi
    break
  fi
  if [ -n "$token" ]; then # renewal: only our own live record
    mine "$hold" && break
    flock -u 9
    echo "realme-check: NOT RENEWED — your lease of $hold was released or expired; take a new one with --lease $hold (no --token)"
    exit 2
  fi
  if [ -z "$holder" ] || mine "$hold"; then break; fi
  now=$(date +%s)
  [ "$now" -lt "$deadline" ] || held_exit
  flock -u 9
  [ -n "$waited" ] || echo "realme-check: $(describe); waiting up to $wait s (no FIFO order)" >&2
  waited=1
  left=$((deadline - now))
  sleep $((left < poll ? left : poll))
done
# lock held; the phone is free, already ours, or (plain check) read-only
if [ -n "$hold" ]; then
  [ -n "$stale" ] && echo "realme-check: lease of $stale was stale, taken over" >&2
  renew=0
  mine "$hold" && renew=1
  now=$(date +%s) since=$now
  if [ "$renew" = 1 ]; then case $hsince in '' | *[!0-9]*) ;; *) since=$hsince ;; esac; fi
  # a renewal keeps its token (a token-less legacy record gets one now); a new lease always gets a fresh one
  mytoken=$token
  [ -n "$mytoken" ] || mytoken=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
  if [ "${#mytoken}" -lt 8 ]; then flock -u 9; fail "could not read a random token from /dev/urandom"; fi
  me="-" hp=${RC_HOLDER_PID:-${CLAUDE_PID:-}}
  case $hp in '' | *[!0-9]*) ;; *) if st=$(starttime "$hp"); then me="$hp:$st"; fi ;; esac
  if ! { printf '%s %s %s %s %s %s\n' "$hold" $((now + ttl * 60)) "$me" "${sess:--}" "$since" "$mytoken" > "$hf.tmp" && mv -f "$hf.tmp" "$hf"; } 2>/dev/null; then
    flock -u 9
    fail "the lease file $hf could not be written"
  fi
  # a legacy single-phone file of ours: drop it so --release has one file to remove
  if [ "$src" = "$hdir/hold" ] && [ "$renew" = 1 ]; then rm -f "$hdir/hold"; fi
  [ "$renew" = 1 ] || created=1
fi
flock -u 9
forced_say

adb=${RC_ADB:-/run/current-system/sw/bin/adb}
at=${RC_ADB_TIMEOUT:-15}
[ -x "$adb" ] || adb=$(command -v adb || true)
[ -n "$adb" ] || fail "adb is not installed on $self"
# a client call with no server running would start one outside adb-server.service
pgrep -x adb >/dev/null 2>&1 || fail "no adb server runs on $self (systemctl --user status adb-server)"
# ash CMD: adb shell, never fatal; prints the output without CRs, empty when adb failed or timed out
ash() { local out=""; out=$(timeout "$at" "$adb" -s "$serial" shell "$@" 2>/dev/null) || true; printf '%s' "${out//$'\r'/}"; }

rc=0
devs=$(timeout "$at" "$adb" devices 2>/dev/null) || rc=$?
if [ "$rc" = 124 ]; then fail "\`adb devices\` timed out after $at s"; fi
[ "$rc" = 0 ] || fail "\`adb devices\` failed (exit $rc)"
st=$(awk -v s="$serial" '{ sub(/\r$/, "") } $1 == s { print $2 }' <<< "$devs")
case $st in
  device) ;;
  unauthorized) fail "adb lists $serial as unauthorized: accept the USB debugging prompt on the phone" ;;
  offline) fail "adb lists $serial as offline: replug the USB cable (DESK hub)" ;;
  '') fail "adb does not list $serial: USB cable/DESK hub, or adb lost it after a suspend" ;;
  *) fail "adb lists $serial as '$st'" ;;
esac

screen() {
  local out
  out=$(ash 'dumpsys power | grep -m1 mWakefulness=; dumpsys window | grep -m1 isKeyguardShowing=')
  [ -n "$out" ] || fail "adb shell on $serial gave no answer (failed or timed out after $at s)"
  awake=0 locked=1
  case $out in *mWakefulness=Awake*) awake=1 ;; esac
  case $out in *isKeyguardShowing=false*) locked=0 ;; esac
}
screen
if [ "$awake" = 0 ] && [ "$fix" = 1 ]; then ash 'input keyevent KEYCODE_WAKEUP' >/dev/null; sleep 1; screen; fi
[ "$awake" = 1 ] || fail "the phone's screen is off and did not wake"
if [ "$locked" = 1 ] && [ "$fix" = 1 ]; then ash 'wm dismiss-keyguard' >/dev/null; sleep 1; screen; fi
[ "$locked" = 0 ] || fail "the phone is locked: unlock it"

# captured first: `ash … | grep -q` under pipefail fails on a match (grep exits early, the writer dies of SIGPIPE)
unix=""
read_unix() { unix=$(ash 'cat /proc/net/unix'); [ -n "$unix" ] || fail "adb shell on $serial gave no answer reading /proc/net/unix"; }
has_sock() { read_unix; grep -Eq "@${sock}\$" <<< "$unix"; }
if ! has_sock; then
  [ "$fix" = 1 ] || fail "no @$sock socket: Edge Canary is not running"
  ash "monkey -p $pkg -c android.intent.category.LAUNCHER 1" >/dev/null
  for _ in 1 2 3 4 5 6 7 8; do sleep 1; if has_sock; then break; fi; done
  has_sock || fail "no @$sock socket after starting Edge Canary ($pkg)"
fi

if [ -n "$heldby" ]; then
  echo "realme-check: NOT AVAILABLE — $heldby; phone (read-only check): ready"
  exit 2
fi
if [ -n "$hold" ]; then
  echo "realme-check: ready ($serial, screen on, unlocked, @$sock) — held by $hold for $ttl min"
  echo "realme-check: token $mytoken (renew and --release need --token $mytoken or RC_TOKEN)"
else
  echo "realme-check: ready ($serial, screen on, unlocked, @$sock)"
fi
exit 0
