#!/usr/bin/env bash
# Tests of user/app/test-automation (AINF-703): diego-notify, realme-check, test-host and its probe/lease scripts, run
# from the sources under bash -euo pipefail (what writeShellApplication wraps them in) with stubs first on PATH:
#   ssh            records its argv; the DESK desktop target runs the remote command under `zsh -c` (DESK's login shell,
#                  so zsh-only expansions like a leading `=` are caught) with the stub notify-send; the VPS target runs
#                  test-host-leases.sh under plain `sh -s` (no errexit, as on the VPS); other targets print a canned probe
#   curl           records the JSON body, prints an HTTP status: 200, 404 for /notify when $W/notify404 exists, 000+fail
#                  when $W/curl.fail exists
#   notify-send    records argv one per line; fails when $W/notify.fail exists
#   adb            canned `devices`, dumpsys, /proc/net/unix; wake/unlock/monkey change them on demand; exit codes and a
#                  real hang (past RC_ADB_TIMEOUT) on demand
#   pgrep          answers from $W/procs (-x NAME lines, our uid), $W/procs.other (-x NAME of another uid: not seen with
#                  -u) and $W/procs.f (-f command lines); gamemoded records calls
#   tailscale      prints $W/ts.json;  diego-notify (for realme-check) records its argv
# Covers: channels + exit codes (0/1/3/4/64), /notify + 404 fallback to /deploy, dedupe, hourly cap, urgency, HTML
# escaping, remote quoting under zsh (a leading `=`, an injection attempt); realme-check ready / unauthorized / absent /
# offline / adb non-zero / adb hang / no server / silent shell / wake / locked / socket / monkey / Chrome-only socket /
# wrong machine / lease / release / expired lease / lock busy (5) / --no-notify / --no-fix; the device lease: reservation
# before any adb call, status, holder pid+start time+session, dead or reused pid = stale, TTL over a live pid, failed
# check drops a new reservation but keeps a renewal, per-serial files, the legacy file, --wait timeout and two waiters,
# token-guarded renew/release (same session + same label refused; a renewal only renews its own live record; token
# length; legacy record only for a token-less caller), --force-release --lease in one step, RC_HOLD_DIR only with
# RC_TEST=1, read-only plain check under a lease,
# --force-release (log + notify), --ttl cap 240, --wait needs --lease, fixed lease dir + unusable dir/lock (exit 1,
# notified), a failing check's drop under a busy lock (exit 1, not 5); the probe's gaming lock (stubbed via TH_GAMING_LOCK) and Realme holder, shown by
# test-host status / pick --need android; the probe's gaming signals
# (Steam reaper, wineserver, gamemoded only when running) and its output format on this machine; test-host status / pick
# (load, leases, gaming, needs, gpu busy, own lease, offline, unreachable, VPS down, store error) / lease / release /
# validation / expiry / list writes nothing / read-only store leaves the file intact.
# Not covered: the real phone, the real relay/Telegram, a real ssh hop, tailscale's real JSON (the jq path is fed a
# trimmed copy of its shape).
# Usage: scripts/tests/test-automation-test.sh   (exit 0 = all pass; TA_SRC=<dir> runs another copy of the sources)
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
src=${TA_SRC:-$here/user/app/test-automation}
W=$(mktemp -d "${TMPDIR:-/tmp}/test-automation-test.XXXXXX")
trap 'chmod -R u+w "$W" 2>/dev/null; rm -rf "$W"' EXIT
pass=0 fail=0
ok() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "  FAIL $1: got '$2' want '$3'"; fi; }
has() { if grep -qF -- "$3" "$2" 2>/dev/null; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "  FAIL $1: '$3' not in $2:"; sed 's/^/    | /' "$2" 2>/dev/null | head -20; fi; }
hasnt() { if grep -qF -- "$3" "$2" 2>/dev/null; then fail=$((fail + 1)); echo "  FAIL $1: '$3' found in $2"; else pass=$((pass + 1)); fi; }
command -v zsh >/dev/null || { echo "test-automation-test: zsh is needed (DESK's login shell is simulated with it)"; exit 2; }
mkdir -p "$W/bin" "$W/home" "$W/vps" "$W/run"
: > "$W/procs"; : > "$W/procs.f"

cat > "$W/bin/ssh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$W/ssh.log"
while [ \$# -gt 0 ]; do case \$1 in -F|-o|-p) shift 2 ;; -*) shift ;; *) break ;; esac; done
t=\$1; shift
[ -e "$W/down.\$t" ] && exit 255
case \$t in
  akunito@100.64.0.5) exec zsh -c "\$1" ;;
  akunito@100.64.0.6) shift 3; d="$W/vps"; [ -e "$W/vps.broken" ] && d=/dev/null/nope; TH_LEASE_DIR=\$d exec sh -s -- "\$@" ;;
  *) cat > /dev/null; cat "$W/probe.\$t" ;;
esac
EOF
cat > "$W/bin/curl" <<EOF
#!/usr/bin/env bash
cat >> "$W/curl.log"; echo >> "$W/curl.log"; printf '%s\n' "\$*" >> "$W/curl.args"
[ -e "$W/curl.fail" ] && { printf 000; exit 7; }
for u; do :; done
case \$u in */notify) [ -e "$W/notify404" ] && { printf 404; exit 0; } ;; esac
printf 200
EOF
cat > "$W/bin/notify-send" <<EOF
#!/usr/bin/env bash
{ echo "--- \$DBUS_SESSION_BUS_ADDRESS"; printf '%s\n' "\$@"; } >> "$W/notify.log"
[ ! -e "$W/notify.fail" ]
EOF
cat > "$W/bin/diego-notify" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$W/dn.log"
EOF
cat > "$W/bin/tailscale" <<EOF
#!/usr/bin/env bash
cat "$W/ts.json"
EOF
cat > "$W/bin/hostname" <<'EOF'
#!/bin/sh
echo testbox
EOF
cat > "$W/bin/pgrep" <<EOF
#!/usr/bin/env bash
own=""
while [ \$# -gt 0 ]; do case \$1 in -u) own=1; shift 2 ;; -x) shift; grep -qxF -- "\$1" "$W/procs" && exit 0; [ -z "\$own" ] && grep -qxF -- "\$1" "$W/procs.other" 2>/dev/null; exit ;; -f) shift; grep -qE -- "\$1" "$W/procs.f"; exit ;; *) shift ;; esac; done
exit 1
EOF
cat > "$W/bin/gamemoded" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$W/gamemoded.log"; echo "gamemode is active"
EOF
# adb: state files under $W/adb/
cat > "$W/bin/adb" <<EOF
#!/usr/bin/env bash
A=$W/adb
printf '%s\n' "\$*" >> "\$A/log"
[ -e "\$A/hang" ] && exec sleep 30
if [ "\$1" = devices ]; then
  [ -e "\$A/devices.rc" ] && exit "\$(cat "\$A/devices.rc")"
  echo "List of devices attached"; cat "\$A/devices"; exit 0
fi
[ "\$1" = -s ] && [ "\$3" = shell ] || exit 1
[ -e "\$A/shell.rc" ] && exit "\$(cat "\$A/shell.rc")"
c=\$4
case \$c in
  *dumpsys*) cat "\$A/screen" ;;
  *KEYCODE_WAKEUP*) [ -e "\$A/wake.fixes" ] && sed -i 's/Asleep/Awake/' "\$A/screen" ;;
  *dismiss-keyguard*) [ -e "\$A/unlock.fixes" ] && sed -i 's/isKeyguardShowing=true/isKeyguardShowing=false/' "\$A/screen" ;;
  *proc/net/unix*) printf '%s\r\n' "Num RefCount Protocol Flags Type St Inode Path"; cat "\$A/unix" ;;
  *monkey*) [ -e "\$A/monkey.fixes" ] && echo "0000: 00000002 00000000 00010000 0001 01 123 @chrome_devtools_remote" >> "\$A/unix" ;;
esac
exit 0
EOF
chmod +x "$W"/bin/*
# TH_GAMING_LOCK: the probe's gaming lock, absent unless a test creates it (the real /run/llama-gaming/lock exists while
# Diego games, which failed 3 probe tests on 2026-12-14)
# RC_HOLD_DIR (+ RC_TEST=1, without which both scripts ignore it): realme-check's and the probe's lease dir
export PATH="$W/bin:$PATH" HOME="$W/home" XDG_STATE_HOME="$W/state" XDG_RUNTIME_DIR="$W/run" TH_GAMING_LOCK="$W/gaming.lock" RC_HOLD_DIR="$W/run/realme-check" RC_TEST=1

# ------------------------------------------------------------------------------------------------------------ diego-notify
dn() { env DBUS_SESSION_BUS_ADDRESS=unix:path=/test/bus DN_RELAY_URL=http://relay.test DN_DESKTOP_SSH=akunito@100.64.0.5 DN_DESKTOP_PROFILE=DESK "$@"; }
dnrun() { : > "$W/out"; dn bash -euo pipefail "$src/diego-notify.sh" "$@" > "$W/out" 2>&1; echo $?; }
reset_dn() { rm -rf "$W/state" "$W/notify.log" "$W/curl.log" "$W/curl.args" "$W/ssh.log" "$W/curl.fail" "$W/notify.fail" "$W/notify404" "$W"/down.*; }

echo "== diego-notify on DESK"
reset_dn
ok "desk exit" "$(TA_SELF=DESK dnrun "Prueba <1>" 'body & <b>x</b>')" 0
has "desk line" "$W/out" "desktop DESK ok | telegram ok"
has "notify urgency normal" "$W/notify.log" "normal"
has "notify title" "$W/notify.log" "Prueba <1>"
has "notify bus" "$W/notify.log" "--- unix:path=/test/bus"
hasnt "no 'from' suffix on DESK" "$W/notify.log" "— DESK"
has "/notify path" "$W/curl.args" "http://relay.test/notify"
has "/notify plain title" "$W/curl.log" '"title": "Prueba <1>"'
has "/notify plain body" "$W/curl.log" '"body": "body & <b>x</b>"'
has "/notify not urgent" "$W/curl.log" '"urgent": false'
has "/notify hostname" "$W/curl.log" '"hostname": "testbox"'
hasnt "no /deploy when /notify answers" "$W/curl.args" "/deploy"
ok "no ssh from DESK" "$([ -e "$W/ssh.log" ] && echo yes || echo no)" no
ok "dedupe exit" "$(TA_SELF=DESK dnrun "Prueba <1>" 'body & <b>x</b>')" 0
has "dedupe line" "$W/out" "not sent again"
ok "dedupe: one telegram" "$(grep -c '"title"' "$W/curl.log")" 1
ok "urgent exit" "$(TA_SELF=DESK dnrun --urgent "Prueba <1>" 'body & <b>x</b>')" 0
has "urgent critical" "$W/notify.log" "critical"
has "/notify urgent" "$W/curl.log" '"urgent": true'

echo "== diego-notify: bot without /notify (404) -> /deploy"
reset_dn; touch "$W/notify404"
ok "fallback exit" "$(TA_SELF=DESK dnrun --urgent "Prueba <1>" 'body & <b>x</b>')" 0
has "fallback line" "$W/out" "telegram ok (via /deploy: bot without /notify)"
has "fallback path" "$W/curl.args" "http://relay.test/deploy"
has "fallback escaped body" "$W/curl.log" 'body &amp; &lt;b&gt;x&lt;/b&gt;'
has "fallback title bold" "$W/curl.log" '🚨 <b>Prueba &lt;1&gt;</b> · DESK'

echo "== diego-notify failures and limits"
reset_dn; touch "$W/curl.fail"
ok "telegram down = partial" "$(TA_SELF=DESK dnrun T B)" 3
has "telegram failed line" "$W/out" "telegram FAILED (relay http://relay.test)"
hasnt "no /deploy after a dead /notify" "$W/curl.args" "/deploy"
reset_dn; touch "$W/curl.fail" "$W/notify.fail"
ok "both down" "$(TA_SELF=DESK dnrun T B)" 1
ok "nothing sent = no dedupe stamp" "$(ls "$W/state/diego-notify" 2>/dev/null | wc -l)" 0
reset_dn
ok "cap: first" "$(DN_MAX_PER_HOUR=1 TA_SELF=DESK dnrun T one)" 0
ok "cap: second" "$(DN_MAX_PER_HOUR=1 TA_SELF=DESK dnrun T two)" 4
has "cap line" "$W/out" "cap 1"
ok "usage none" "$(TA_SELF=DESK dnrun)" 64
ok "usage three" "$(TA_SELF=DESK dnrun a b c)" 64
ok "usage empty title" "$(TA_SELF=DESK dnrun '' b)" 64
ok "usage bad flag" "$(TA_SELF=DESK dnrun --loud a b)" 64

echo "== diego-notify from X13 (desktop on DESK over ssh, remote shell zsh)"
reset_dn
weird="it's \"quoted\" \$(touch $W/pwned) \`id\` \\\\ end"$'\n'"line2 ; rm -rf /nope"
ok "x13 exit" "$(TA_SELF=LAPTOP_X13 dnrun "T $HOME" "$weird")" 0
has "x13 line" "$W/out" "desktop DESK ok via ssh (+ local)"
has "ssh target" "$W/ssh.log" "akunito@100.64.0.5"
has "ssh batchmode" "$W/ssh.log" "BatchMode=yes"
ok "injection not executed" "$([ -e "$W/pwned" ] && echo yes || echo no)" no
remote() { awk '/^--- unix:path=\/run\/user\//{f=1;next} /^---/{f=0} f' "$W/notify.log"; }
ok "remote body verbatim" "$(remote | tail -n 3)" "$weird"$'\n'"— LAPTOP_X13"
has "remote bus" "$W/notify.log" "--- unix:path=/run/user/$(id -u)/bus"
reset_dn
ok "title '=' exit" "$(TA_SELF=LAPTOP_X13 dnrun "=foo bar" "=body")" 0
has "title '=' line" "$W/out" "desktop DESK ok via ssh"
ok "title '=' verbatim under zsh" "$(remote | sed -n '/^--$/,$p' | sed -n 2,3p)" "=foo bar"$'\n'"=body"
touch "$W/down.akunito@100.64.0.5"; rm -rf "$W/state"
ok "DESK unreachable = partial" "$(TA_SELF=LAPTOP_X13 dnrun T2 B2)" 3
has "desk failed line" "$W/out" "desktop DESK FAILED (ssh akunito@100.64.0.5"
rm -f "$W/down.akunito@100.64.0.5"

# ------------------------------------------------------------------------------------------------------------ realme-check
A=$W/adb
reset_adb() {
  rm -rf "$A" "$W/dn.log" "$W/run/realme-check"; mkdir -p "$A"
  printf '603a358f\tdevice usb:3-2.1.2 product:RMX3311EEA\r\n' > "$A/devices"
  printf '  mWakefulness=Awake\r\n    isKeyguardShowing=false\r\n' > "$A/screen"
  printf '0000: 00000002 00000000 00010000 0001 01 99 @chrome_devtools_remote\r\n' > "$A/unix"
  echo adb > "$W/procs"
}
# the session running this suite has its own CLAUDE_PID/CLAUDE_CODE_SESSION_ID: never let them into a lease under test
rcenv() { env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID TA_SELF="${SELF:-DESK}" RC_ADB="$W/bin/adb" RC_ADB_TIMEOUT="${RCT:-15}" "$@"; }
rc() { : > "$W/out"; rcenv bash -euo pipefail "$src/realme-check.sh" "$@" > "$W/out" 2>&1; echo $?; }
tok() { awk '/^realme-check: token /{ print $3 }' "$W/out"; }
rcs() { local se=$1; shift; : > "$W/out"; rcenv env CLAUDE_CODE_SESSION_ID="$se" bash -euo pipefail "$src/realme-check.sh" "$@" > "$W/out" 2>&1; echo $?; }
rcbg() { local o=$1; shift; rcenv bash -euo pipefail "$src/realme-check.sh" "$@" > "$o" 2>&1; echo $? >> "$o.rc"; }
H=$W/run/realme-check/hold.603a358f

echo "== realme-check"
reset_adb
ok "ready" "$(rc --purpose 'LW-1 e2e')" 0
has "ready line" "$W/out" "ready (603a358f, screen on, unlocked, @chrome_devtools_remote)"
ok "ready: one line, no stderr noise" "$(wc -l < "$W/out")" 1
ok "ready: no notify" "$([ -e "$W/dn.log" ] && echo yes || echo no)" no
ok "wrong machine" "$(SELF=LAPTOP_X13 rc)" 3
has "wrong machine line" "$W/out" "on DESK's USB, not on LAPTOP_X13"
reset_adb; printf '603a358f\tunauthorized usb:3-2\r\n' > "$A/devices"
ok "unauthorized" "$(rc --purpose 'LW-1 e2e')" 1
has "unauthorized line" "$W/out" "unauthorized: accept the USB debugging prompt"
has "notify urgent" "$W/dn.log" "--urgent Realme no disponible para tests LW-1 e2e: adb lists 603a358f as unauthorized"
reset_adb; : > "$A/devices"
ok "absent" "$(rc)" 1
has "absent line" "$W/out" "adb does not list 603a358f"
reset_adb; printf '603a358f\toffline\r\n' > "$A/devices"
ok "offline" "$(rc --no-notify)" 1
ok "--no-notify" "$([ -e "$W/dn.log" ] && echo yes || echo no)" no
ok "never kill-server" "$(grep -c kill-server "$A/log")" 0

echo "== realme-check: adb itself failing (every path prints + notifies)"
reset_adb; echo 1 > "$A/devices.rc"
ok "adb devices exit 1" "$(rc --purpose P)" 1
has "adb devices exit line" "$W/out" "NOT READY — \`adb devices\` failed (exit 1)"
has "adb devices exit notified" "$W/dn.log" "--urgent Realme no disponible para tests P: \`adb devices\` failed (exit 1)"
reset_adb; touch "$A/hang"
ok "adb devices hangs" "$(RCT=1 rc --purpose P)" 1
has "adb hang line" "$W/out" "NOT READY — \`adb devices\` timed out after 1 s"
has "adb hang notified" "$W/dn.log" "timed out after 1 s"
reset_adb; echo 137 > "$A/shell.rc"
ok "adb shell killed" "$(rc --purpose P)" 1
has "adb shell line" "$W/out" "NOT READY — adb shell on 603a358f gave no answer"
has "adb shell notified" "$W/dn.log" "gave no answer"
reset_adb; : > "$W/procs"
ok "no adb server" "$(rc --purpose P)" 1
has "no server line" "$W/out" "NOT READY — no adb server runs on DESK"
ok "no server: adb never called" "$(cat "$A/log" 2>/dev/null | wc -l)" 0
reset_adb; sed -i 's/Awake/Asleep/' "$A/screen"; touch "$A/wake.fixes"
ok "asleep, woken" "$(rc)" 0
has "wakeup sent" "$A/log" "KEYCODE_WAKEUP"
reset_adb; sed -i 's/Awake/Asleep/' "$A/screen"; touch "$A/wake.fixes"
ok "asleep --no-fix" "$(rc --no-fix)" 1
hasnt "no wakeup with --no-fix" "$A/log" "KEYCODE_WAKEUP"
reset_adb; sed -i 's/isKeyguardShowing=false/isKeyguardShowing=true/' "$A/screen"
ok "locked" "$(rc)" 1
has "locked line" "$W/out" "the phone is locked: unlock it"
has "dismiss tried" "$A/log" "dismiss-keyguard"
reset_adb; sed -i 's/isKeyguardShowing=false/isKeyguardShowing=true/' "$A/screen"; touch "$A/unlock.fixes"
ok "swipe lock dismissed" "$(rc)" 0
reset_adb; printf '0000: 00000002 00000000 00010000 0001 01 99 @chrome_devtools_remote_4242\r\n' > "$A/unix"
ok "chrome-only socket, no fix" "$(rc --no-fix)" 1
has "socket line" "$W/out" "no @chrome_devtools_remote socket"
touch "$A/monkey.fixes"
ok "edge launched" "$(rc)" 0
has "monkey sent" "$A/log" "monkey -p com.microsoft.emmx.canary"
reset_adb; : > "$A/unix"
ok "edge never comes" "$(rc)" 1
has "after starting" "$W/out" "after starting Edge Canary"

echo "== realme-check lease"
reset_adb
ok "lease A" "$(rc --lease projA)" 0
has "lease line" "$W/out" "held by projA for 120 min"
TA=$(tok)
ok "token printed (16 hex)" "$(printf '%s' "$TA" | grep -cxE '[0-9a-f]{16}')" 1
ok "token recorded" "$(awk '{ print $6 }' "$H")" "$TA"
: > "$A/log"
rm -f "$W/dn.log"
ok "B blocked" "$(rc --lease projB --purpose 'LW-2 e2e')" 2
has "held line" "$W/out" "NOT AVAILABLE — held by projA until"
hasnt "held line never shows the token" "$W/out" "$TA"
ok "B blocked: phone untouched" "$(wc -l < "$A/log")" 0
has "held: Diego notified" "$W/dn.log" "Realme ocupado LW-2 e2e: held by projA until"
hasnt "held: not urgent" "$W/dn.log" "--urgent"
rm -f "$W/dn.log"
ok "held --no-notify" "$(rc --lease projB --no-notify)" 2
ok "held --no-notify: silent" "$([ -e "$W/dn.log" ] && echo yes || echo no)" no
ok "A renews with its token (--hold alias)" "$(rc --hold projA --token "$TA")" 0
ok "renewal keeps the token" "$(tok)" "$TA"
ok "A renews via RC_TOKEN" "$(RC_TOKEN=$TA rc --lease projA)" 0
ok "release by B is a no-op" "$(rc --release projB)" 0
has "release noop line" "$W/out" "projB holds nothing (holder: projA)"
ok "release A without token = refused" "$(rc --release projA)" 2
has "release refused line" "$W/out" "projA is live under another token, not released (pass --token T from its --lease, or ask Diego)"
hasnt "refusal never points an agent at --force-release" "$W/out" "force-release"
ok "release A with a wrong token = refused" "$(rc --release projA --token 0123456789abcdef)" 2
ok "release A" "$(rc --release projA --token "$TA")" 0
ok "B now" "$(rc --lease projB)" 0
printf 'projB %s - - 1 abcd\n' $(( $(date +%s) - 5 )) > "$H"
ok "expired lease ignored" "$(rc --lease projC)" 0
ok "bad project name" "$(rc --lease 'a;b')" 64
ok "lease+release" "$(rc --lease a --release a)" 64
ok "bad ttl" "$(rc --lease a --ttl x)" 64
ok "ttl 0" "$(rc --lease a --ttl 0)" 64
ok "ttl leading zero (octal)" "$(rc --lease a --ttl 08)" 64
rc --force-release --no-notify > /dev/null
ok "ttl 240 ok" "$(rc --lease ttlcap --ttl 240)" 0
ok "ttl 241 = usage" "$(rc --lease a --ttl 241)" 64
has "ttl cap line" "$W/out" "at most 240 min"
ok "ttl huge = usage" "$(rc --lease a --ttl 99999999999999999999)" 64
ok "bad wait" "$(rc --lease a --wait x)" 64
ok "wait leading zero (octal)" "$(rc --lease a --wait 05)" 64
ok "wait without lease" "$(rc --wait 3)" 64
has "wait without lease line" "$W/out" "--wait needs --lease"
ok "status+lease" "$(rc --status --lease a)" 64
ok "release+wait" "$(rc --release a --wait 3)" 64
ok "status+wait" "$(rc --status --wait 3)" 64
ok "force+release" "$(rc --force-release --release a)" 64
ok "bad token" "$(rc --lease a --token 'XY;z')" 64
ok "short token = usage (N3)" "$(rc --lease a --token abc)" 64
has "short token line" "$W/out" "a token is 16..64 hex characters"
hasnt "short token: no urandom message" "$W/out" "urandom"
ok "token of 65 = usage" "$(rc --lease a --token "$(printf '%065d' 0)")" 64
ok "wait + token = usage (a renewal never waits)" "$(rc --lease a --token 0123456789abcdef --wait 3)" 64
ok "force + token = usage" "$(rc --force-release --token 0123456789abcdef)" 64
ok "force + status = usage" "$(rc --force-release --status)" 64
ok "force + lease + wait = usage" "$(rc --force-release --lease a --wait 3)" 64
ok "bad serial" "$(RC_SERIAL='x/y' rc --status)" 64
reset_adb; mkdir -p "$H.tmp"
ok "lease write fails = not ready" "$(rc --lease projW --purpose P)" 1
has "lease write line" "$W/out" "NOT READY — the lease file $H could not be written"
hasnt "lease write: no 'held by'" "$W/out" "held by projW"
has "lease write notified" "$W/dn.log" "could not be written"
ok "lease write fails before any adb call" "$(cat "$A/log" 2>/dev/null | wc -l)" 0
reset_adb; mkdir -p "$W/run/realme-check"
( exec 8>>"$W/run/realme-check/lock.603a358f"; flock 8; sleep 12 ) &
lockpid=$!; sleep 0.3
ok "lease file locked = 5" "$(rc --lease projD)" 5
has "lock busy line" "$W/out" "locked by another realme-check for 10 s, retry"
kill "$lockpid" 2>/dev/null; wait "$lockpid" 2>/dev/null

echo "== realme-check lease dir (fixed path, no /tmp fallback)"
has "default dir is /run/user/UID" "$src/realme-check.sh" 'hdir=/run/user/$(id -u)/realme-check'
has "RC_HOLD_DIR only with RC_TEST=1" "$src/realme-check.sh" 'if [ "${RC_TEST:-}" = 1 ] && [ -n "${RC_HOLD_DIR:-}" ]; then hdir=$RC_HOLD_DIR; fi'
hasnt "no /tmp fallback" "$src/realme-check.sh" '/tmp/realme-check'
has "probe uses the same dir" "$src/test-host-probe.sh" 'hd=/run/user/$(id -u)/realme-check'
has "probe: RC_HOLD_DIR only with RC_TEST=1" "$src/test-host-probe.sh" 'if [ "${RC_TEST:-}" = 1 ] && [ -n "${RC_HOLD_DIR:-}" ]; then hd=$RC_HOLD_DIR; fi'
# without RC_TEST an unusable RC_HOLD_DIR must be ignored: --status then reads the real fixed dir (read-only; free or held)
mkdir -p "$W/ro"; chmod a-w "$W/ro"
r=$(RC_TEST=0 RC_HOLD_DIR=$W/ro/x rc --status)
ok "RC_TEST unset: RC_HOLD_DIR ignored (status 0|2, not 1)" "$(case $r in 0 | 2) echo ignored ;; *) echo "used ($r)" ;; esac)" ignored
hasnt "RC_TEST unset: the override path never appears" "$W/out" "$W/ro/x"
chmod u+w "$W/ro"
reset_adb; mkdir -p "$W/ro"; chmod a-w "$W/ro"
ok "dir cannot be created = 1" "$(RC_HOLD_DIR=$W/ro/x rc --lease p --purpose P)" 1
has "dir line" "$W/out" "NOT READY — the lease directory $W/ro/x cannot be created"
has "dir notified" "$W/dn.log" "--urgent Realme no disponible para tests P: the lease directory"
mkdir -p "$W/rolock"; touch "$W/rolock/lock.603a358f"; chmod a-w "$W/rolock/lock.603a358f"
ok "lock cannot be opened = 1" "$(RC_HOLD_DIR=$W/rolock rc --purpose P)" 1
has "lock open line" "$W/out" "NOT READY — the lease lock $W/rolock/lock.603a358f cannot be opened"
chmod u+w "$W/ro" "$W/rolock/lock.603a358f"

echo "== realme-check: a plain check under someone's lease is read-only"
reset_adb
ok "A leases" "$(rc --lease projA)" 0
TA=$(tok)
sed -i 's/Awake/Asleep/' "$A/screen"; touch "$A/wake.fixes"; : > "$A/log"; rm -f "$W/dn.log"
ok "plain check, held, asleep = 2" "$(rc --purpose probe)" 2
has "read-only line" "$W/out" "NOT AVAILABLE — held by projA until"
has "phone state named" "$W/out" "phone (read-only check): the phone's screen is off"
hasnt "no wake under a lease" "$A/log" "KEYCODE_WAKEUP"
ok "read-only under a lease: no notification at all (N4)" "$([ -e "$W/dn.log" ] && echo yes || echo no)" no
sed -i 's/Asleep/Awake/' "$A/screen"; printf '0000: 00000002 00000000 00010000 0001 01 99 @x\r\n' > "$A/unix"; touch "$A/monkey.fixes"; : > "$A/log"
ok "plain check, held, no socket = 2" "$(rc --no-notify)" 2
hasnt "no Edge launch under a lease" "$A/log" "monkey"
reset_adb; rc --lease projA > /dev/null; : > "$A/log"
rm -f "$W/dn.log"
ok "plain check, held, phone ready = 2" "$(rc)" 2
has "ready but held line" "$W/out" "phone (read-only check): ready"
ok "ready but held: silent" "$([ -e "$W/dn.log" ] && echo yes || echo no)" no

echo "== realme-check --force-release"
reset_adb
ok "nothing to force" "$(rc --force-release)" 0
has "nothing line" "$W/out" "603a358f has no live lease"
ok "A leases" "$(rc --lease projA)" 0
rm -f "$W/dn.log"
ok "force-release" "$(SSH_CONNECTION='100.64.0.8 51000 100.64.0.5 22' rcenv env CLAUDE_CODE_SESSION_ID=hum bash -euo pipefail "$src/realme-check.sh" --force-release > "$W/out" 2>&1; echo $?)" 0
has "force line" "$W/out" "lease of projA (pid -, session -) force-released by $(id -un)@DESK over ssh from 100.64.0.8, session hum"
has "forced.log" "$W/run/realme-check/forced.log" "force-released by $(id -un)@DESK over ssh from 100.64.0.8"
has "force notified" "$W/dn.log" "Realme lease forzado"
ok "phone free after force" "$(rc --status)" 0
ok "B leases" "$(rc --lease projB)" 0
TB=$(tok); rm -f "$W/dn.log"
ok "force-release --lease Z (one locked step)" "$(rc --force-release --lease projZ)" 0
has "force+lease line" "$W/out" "lease of projB (pid -, session -) force-released by $(id -un)@DESK for projZ"
has "force+lease ready" "$W/out" "held by projZ for 120 min"
TZ=$(tok)
ok "force+lease prints a fresh token" "$(printf '%s' "$TZ" | grep -cxE '[0-9a-f]{16}')$([ "$TZ" != "$TB" ] && echo ' new')" "1 new"
ok "Z holds with that token" "$(awk '{ print $1, $6 }' "$H")" "projZ $TZ"
has "force+lease notified" "$W/dn.log" "Realme lease forzado"
ok "B's old token is dead" "$(rc --lease projB --token "$TB")" 2
rc --release projZ --token "$TZ" > /dev/null
ok "force-release --lease on a free phone" "$(rc --force-release --lease projY)" 0
has "free: plain lease" "$W/out" "held by projY for 120 min"
hasnt "free: nothing forced" "$W/out" "force-released"
rc --release projY --token "$(tok)" > /dev/null

echo "== realme-check lease: reservation, status, holder pid, stale holder"
reset_adb
ok "status free" "$(rc --status)" 0
has "status free line" "$W/out" "realme-check: 603a358f free"
ok "status: no adb" "$(cat "$A/log" 2>/dev/null | wc -l)" 0
sleep 300 & hpid=$!
ok "lease with holder pid" "$(rcenv env RC_HOLDER_PID=$hpid CLAUDE_CODE_SESSION_ID='sess-1;x' bash -euo pipefail "$src/realme-check.sh" --lease projA > "$W/out" 2>&1; echo $?)" 0
TA=$(tok)
ok "holder record" "$(awk '{ print $1, ($2 > 0), $3 ~ /^'"$hpid"':[0-9]+$/, $4, ($5 > 0), $6 }' "$H")" "projA 1 1 sess-1x 1 $TA"
ok "status held = 2" "$(rc --status)" 2
has "status held line" "$W/out" "603a358f held by projA until"
has "status shows pid + session" "$W/out" "pid $hpid, session sess-1x)"
ok "live pid blocks B" "$(rc --lease projB --no-notify)" 2
since=$(awk '{ print $5 }' "$H"); sleep 1.1
ok "renew keeps since" "$(rc --lease projA --token "$TA"; awk '{ print $5 }' "$H")" "0"$'\n'"$since"
ok "renew without a pid records none" "$(awk '{ print $3 }' "$H")" "-"
rcenv env RC_HOLDER_PID=$hpid RC_TOKEN="$TA" bash "$src/realme-check.sh" --lease projA > /dev/null 2>&1
kill "$hpid"; wait "$hpid" 2>/dev/null
ok "dead holder: status free" "$(rc --status)" 0
has "dead holder: stale named" "$W/out" "free (stale lease of projA (pid $hpid gone))"
ok "dead holder: B takes it" "$(rc --lease projB)" 0
has "taken-over line" "$W/out" "lease of projA (pid $hpid gone) was stale, taken over"
ok "B holds now" "$(awk '{ print $1 }' "$H")" projB
printf 'projR %s %s:1 - %s t1\n' $(( $(date +%s) + 600 )) $$ "$(date +%s)" > "$H"
ok "reused pid (start time differs) = stale" "$(rc --lease projS)" 0
sleep 300 & hpid=$!
printf 'projT %s %s:%s - %s t2\n' $(( $(date +%s) - 1 )) "$hpid" "$(awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$hpid/stat")" "$(date +%s)" > "$H"
ok "TTL expiry wins over a live pid" "$(rc --lease projU)" 0
kill "$hpid"; wait "$hpid" 2>/dev/null
printf 'projV %s junk - %s t3\n' $(( $(date +%s) + 600 )) "$(date +%s)" > "$H"
ok "unparsable pid = TTL decides (held)" "$(rc --lease projW --no-notify)" 2

echo "== realme-check lease: a failing check drops a new reservation, keeps a renewal"
reset_adb; : > "$A/devices"
ok "new lease, phone absent" "$(rc --lease projF --no-notify)" 1
ok "reservation dropped" "$(rc --status)" 0
reset_adb
ok "projA leases" "$(rc --lease projA)" 0
TA=$(tok); : > "$A/devices"
ok "projA renew, phone absent" "$(rc --lease projA --token "$TA" --no-notify)" 1
ok "renewed lease kept" "$(rc --status)" 2
# F5: the drop must not die in lock()'s exit 5 when another realme-check holds the lock at that moment
reset_adb; touch "$A/hang"
RCT=3 rcbg "$W/f5" --lease projH --no-notify & fpid=$!
sleep 1
( exec 8>>"$W/run/realme-check/lock.603a358f"; flock 8; sleep 14 ) & lockpid=$!
wait "$fpid"
ok "fail under a busy lock: exit 1, not 5" "$(cat "$W/f5.rc")" 1
has "drop forced line" "$W/f5" "dropping the reservation anyway (token-checked)"
kill "$lockpid" 2>/dev/null; wait "$lockpid" 2>/dev/null
ok "reservation dropped despite the busy lock" "$([ -e "$H" ] && echo yes || echo no)" no

echo "== realme-check lease: per serial"
reset_adb; printf '603a358f\tdevice\r\nbeef42\tdevice\r\n' > "$A/devices"
ok "A on 603a358f" "$(rc --lease projA)" 0
ok "B on another serial" "$(RC_SERIAL=beef42 rc --lease projB)" 0
has "B line names its serial" "$W/out" "ready (beef42,"
ok "two files" "$(ls "$W/run/realme-check" | grep -c '^hold\.')" 2
ok "A still holds 603a358f" "$(rc --status)" 2
ok "beef42 status independent" "$(RC_SERIAL=beef42 rc --status; cat "$W/out")" "2"$'\n'"realme-check: beef42 held by projB until $(date -d "@$(awk '{ print $2 }' "$W/run/realme-check/hold.beef42")" +%H:%M) (since $(date +%H:%M), pid -, session -)"

echo "== realme-check lease: legacy single-phone file (no token: the label decides)"
reset_adb; mkdir -p "$W/run/realme-check"
printf 'old %s\n' $(( $(date +%s) + 600 )) > "$W/run/realme-check/hold"
ok "legacy lease honoured" "$(rc --lease projB --no-notify)" 2
has "legacy holder named" "$W/out" "held by old until"
ok "legacy record: a caller with a token cannot renew it" "$(rc --lease old --token 0123456789abcdef)" 2
ok "legacy record: a caller with a token cannot release it" "$(rc --release old --token 0123456789abcdef)" 2
ok "legacy record: renewed by a caller without a token" "$(rc --lease old)" 0
TO=$(tok)
ok "legacy renewal moves it to hold.SERIAL with a token" "$(awk '{ print $1, $6 }' "$H")" "old $TO"
ok "legacy file dropped on renewal" "$([ -e "$W/run/realme-check/hold" ] && echo yes || echo no)" no
rc --release old --token "$TO" > /dev/null
printf 'old %s\n' $(( $(date +%s) + 600 )) > "$W/run/realme-check/hold"
ok "legacy release by label" "$(rc --release old)" 0
ok "legacy file gone" "$([ -e "$W/run/realme-check/hold" ] && echo yes || echo no)" no
ok "then free" "$(rc --lease projB)" 0

echo "== realme-check lease: waiting acquire (contention, no FIFO)"
reset_adb
ok "A holds" "$(rc --lease projA)" 0
TA=$(tok)
: > "$A/log"; rm -f "$W/dn.log" "$W"/w.*
t0=$(date +%s%N)
ok "wait times out = 2" "$(RC_WAIT_POLL=1 rc --lease projB --wait 2 --purpose 'LW-3 e2e')" 2
el=$(( ($(date +%s%N) - t0) / 1000000 ))
ok "waited ~2 s (2000..4500 ms)" "$([ "$el" -ge 2000 ] && [ "$el" -le 4500 ] && echo y || echo "n ($el ms)")" y
has "timeout line" "$W/out" "NOT AVAILABLE — held by projA until"
has "timeout says it waited" "$W/out" "after waiting 2 s"
ok "waiting line printed once" "$(grep -c 'waiting up to 2 s (no FIFO order)' "$W/out")" 1
ok "one notification, at the timeout" "$(wc -l < "$W/dn.log")" 1
ok "waiting never touched the phone" "$(wc -l < "$A/log")" 0
rcbg "$W/w.b" --lease projB --wait 8 --no-notify & bpid=$!
rcbg "$W/w.c" --lease projC --wait 8 --no-notify & cpid=$!
sleep 1.5
ok "both still waiting" "$(cat "$W"/w.b.rc "$W"/w.c.rc 2>/dev/null | wc -l)" 0
ok "A releases" "$(rc --release projA --token "$TA")" 0
wait "$bpid" "$cpid"
ok "exactly one waiter got it" "$(cat "$W/w.b.rc" "$W/w.c.rc" | sort | tr '\n' ' ')" "0 2 "
wf=$(grep -l 'held by proj[BC] for 120 min' "$W/w.b" "$W/w.c")
win=$(printf '%s' "$wf" | sed 's/.*w\.\(.\)$/proj\1/' | tr bc BC)
ok "winner is the holder" "$(awk '{ print $1 }' "$H")" "$win"
has "loser names the winner" "$(grep -L 'for 120 min' "$W/w.b" "$W/w.c")" "NOT AVAILABLE — held by $win"
ok "only the winner ran device checks (loser never touched the phone)" "$(grep -c 'dumpsys' "$A/log")" 1
rc --release "$win" --token "$(awk '/^realme-check: token /{ print $3 }' "$wf")" > /dev/null
ok "winner released with its token" "$(rc --status)" 0

echo "== realme-check: a renewal (--token) only renews its own live record (N2)"
reset_adb
ok "A leases" "$(rc --lease projA)" 0
TA=$(tok)
ok "A releases" "$(rc --release projA --token "$TA")" 0
: > "$A/log"
ok "renew after release = 2" "$(rc --lease projA --token "$TA")" 2
has "renew refusal line" "$W/out" "NOT RENEWED — your lease of projA was released or expired; take a new one with --lease projA (no --token)"
ok "renew refusal: slot stays free" "$(rc --status)" 0
ok "renew refusal: phone untouched" "$(wc -l < "$A/log")" 0
ok "B leases" "$(rc --lease projB)" 0
ok "A renews while B holds = 2" "$(rc --lease projA --token "$TA")" 2
has "renew refusal (other holder)" "$W/out" "NOT RENEWED — your lease of projA was released or expired"
ok "B untouched by the refused renew" "$(awk '{ print $1 }' "$H")" projB
printf 'projA %s - - 1 %s\n' $(( $(date +%s) - 5 )) "$TA" > "$H"
ok "renew after expiry = 2" "$(rc --lease projA --token "$TA")" 2
ok "a fresh lease after the refusal" "$(rc --lease projA)" 0
ok "the fresh lease has a new token" "$([ "$(tok)" != "$TA" ] && echo new || echo same)" new

echo "== realme-check lease: same session + same label (subagents share CLAUDE_PID and the session id)"
reset_adb
ok "sub1 leases lab" "$(rcs s1 --lease lab)" 0
T1=$(tok)
ok "sub2, same session + label, no token = refused" "$(rcs s1 --lease lab --no-notify)" 2
has "refusal says why" "$W/out" "the label lab is live under another token: pick your own label, or renew with --token T"
ok "other session, no token = refused" "$(rcs s2 --lease lab --no-notify)" 2
ok "same session + label + token = renew" "$(rcs s1 --lease lab --token "$T1")" 0
ok "sub2 cannot release without the token" "$(rcs s1 --release lab)" 2
ok "still held after the refused release" "$(awk '{ print $1, $6 }' "$H")" "lab $T1"
ok "release with the token" "$(rcs s1 --release lab --token "$T1")" 0

# ------------------------------------------------------------------------------------------------------------ test-host
echo "== test-host probe (format on this machine, stub pgrep)"
: > "$W/procs"; : > "$W/procs.f"; rm -rf "$W/gamemoded.log" "$W/gaming.lock" "$W/run/realme-check"
sh "$src/test-host-probe.sh" 603a358f > "$W/realprobe" 2>&1
for k in load1 nproc memavail_kb hostname gaming gpu_busy sway realme; do has "probe key $k" "$W/realprobe" "$k="; done
ok "probe hostname = this kernel's" "$(awk -F= '$1=="hostname"{print $2}' "$W/realprobe")" "$(cat /proc/sys/kernel/hostname)"
ok "probe load numeric" "$(awk -F= '$1=="load1"{print ($2 ~ /^[0-9.]+$/) ? "y" : "n"}' "$W/realprobe")" y
ok "probe memavail numeric" "$(awk -F= '$1=="memavail_kb"{print ($2 ~ /^[0-9]+$/) ? "y" : "n"}' "$W/realprobe")" y
ok "probe gpu_busy empty or numeric" "$(awk -F= '$1=="gpu_busy"{print ($2 ~ /^[0-9]*$/) ? "y" : "n"}' "$W/realprobe")" y
ok "probe: idle = no gaming" "$(grep -x 'gaming=' "$W/realprobe" | wc -l)" 1
ok "probe: gamemoded not running = never asked (no D-Bus activation)" "$([ -e "$W/gamemoded.log" ] && echo yes || echo no)" no
ok "probe: no adb server = realme unknown" "$(grep -x 'realme=unknown' "$W/realprobe" | wc -l)" 1
ok "probe: no lease = no holder" "$(grep -c '^realme_holder=' "$W/realprobe")" 0
touch "$W/gaming.lock"
ok "probe: gaming lock seen" "$(sh "$src/test-host-probe.sh" 603a358f | grep '^gaming=')" "gaming=gaming-lock"
rm -f "$W/gaming.lock"
mkdir -p "$W/run/realme-check"; until_t=$(( $(date +%s) + 600 ))
printf 'projP %s - - %s\n' "$until_t" "$(date +%s)" > "$W/run/realme-check/hold.603a358f"
ok "probe: live lease shown" "$(sh "$src/test-host-probe.sh" 603a358f | grep '^realme_')" "realme_holder=projP"$'\n'"realme_until=$until_t"
ok "probe: other serial's lease not shown" "$(sh "$src/test-host-probe.sh" beef42 | grep -c '^realme_holder=')" 0
sleep 300 & ppid_=$!
printf 'projL %s %s:%s s1 %s\n' "$until_t" "$ppid_" "$(awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$ppid_/stat")" "$(date +%s)" > "$W/run/realme-check/hold.603a358f"
ok "probe: live pid lease shown" "$(sh "$src/test-host-probe.sh" 603a358f | grep '^realme_holder=')" "realme_holder=projL"
kill "$ppid_"; wait "$ppid_" 2>/dev/null
ok "probe: dead pid lease hidden" "$(sh "$src/test-host-probe.sh" 603a358f | grep -c '^realme_holder=')" 0
printf 'projE %s - - 1\n' $(( $(date +%s) - 5 )) > "$W/run/realme-check/hold.603a358f"
ok "probe: expired lease hidden" "$(sh "$src/test-host-probe.sh" 603a358f | grep -c '^realme_holder=')" 0
rm -f "$W/run/realme-check/hold.603a358f"; printf 'projO %s\n' "$until_t" > "$W/run/realme-check/hold"
ok "probe: legacy file shown" "$(sh "$src/test-host-probe.sh" 603a358f | grep '^realme_holder=')" "realme_holder=projO"
ok "probe: RC_HOLD_DIR ignored without RC_TEST=1" "$(RC_TEST=0 sh "$src/test-host-probe.sh" 603a358f | grep -c '^realme_holder=projO')" 0
rm -rf "$W/run/realme-check"
echo "/home/u/.steam/steam/ubuntu12_32/reaper SteamLaunch AppId=1245620 -- /x/proton waitforexitandrun game.exe" > "$W/procs.f"
printf 'wineserver\ngamemoded\n' > "$W/procs"
sh "$src/test-host-probe.sh" 603a358f > "$W/realprobe" 2>&1
has "probe: steam game" "$W/realprobe" "steam-game"
has "probe: wine" "$W/realprobe" "wine"
has "probe: gamemode asked when running" "$W/realprobe" "gamemode"
hasnt "probe: own gamemoded is not other user" "$W/realprobe" "other user"
ok "probe: own gamemoded asked once" "$(cat "$W/gamemoded.log")" "-s"
: > "$W/procs"; : > "$W/procs.f"; rm -f "$W/gamemoded.log"; echo gamemoded > "$W/procs.other"
sh "$src/test-host-probe.sh" 603a358f > "$W/realprobe" 2>&1
ok "probe: another uid's gamemoded alone = not gaming (it idles for hours)" "$(grep '^gaming=' "$W/realprobe")" "gaming="
ok "probe: another uid's gamemoded never asked (no D-Bus activation of ours)" "$([ -e "$W/gamemoded.log" ] && echo yes || echo no)" no
printf 'wineserver\n' > "$W/procs"
sh "$src/test-host-probe.sh" 603a358f > "$W/realprobe" 2>&1
ok "probe: other user's game seen through wine, gamemoded ignored" "$(grep '^gaming=' "$W/realprobe")" "gaming=wine"
: > "$W/procs"; : > "$W/procs.f"; : > "$W/procs.other"

echo "== test-host"
HOSTS="DESK|akunito@desk.test|100.64.0.5|web,android,desktop,gpu|
LAPTOP_X13|akunito@x13.test|100.64.0.8|web,desktop|
DESK_A||100.64.0.11|web,desktop,gpu|no ssh login for akunito
DESK_A_DEV|||web,desktop,gpu|not installed|nixosakudev"
cat > "$W/selfprobe" <<EOF
cat "$W/probe.self"
EOF
probe() { printf 'load1=%s\nnproc=%s\nmemavail_kb=%s\ngaming=%s\nsway=%s\nrealme=%s\ngpu_busy=%s\n' "$1" "$2" "$3" "$4" "$5" "$6" "${7:-}"; }
reset_th() {
  chmod -R u+w "$W/vps" 2>/dev/null; rm -rf "$W/vps" "$W/ssh.log" "$W"/down.* "$W/vps.broken"; mkdir -p "$W/vps"
  probe 0.50 32 40000000 "" yes device 3 > "$W/probe.self"
  probe 8.00 16 17000000 "" yes unknown > "$W/probe.akunito@x13.test"
  echo '{"Self":{"TailscaleIPs":["100.64.0.5"],"Online":true},"Peer":{"a":{"TailscaleIPs":["100.64.0.8"],"Online":true},"b":{"TailscaleIPs":["100.64.0.11"],"Online":true}}}' > "$W/ts.json"
}
th() { : > "$W/out"; : > "$W/err"; TA_SELF=${SELF:-DESK} TH_HOSTS="$HOSTS" TH_LEASE_SSH=akunito@100.64.0.6 TH_LEASE_PORT=56777 TH_PROBE="$W/selfprobe" TH_LEASES="$src/test-host-leases.sh" \
  bash -euo pipefail "$src/test-host.sh" "$@" > "$W/out" 2> "$W/err"; echo $?; }
reset_th
ok "status" "$(th status)" 0
has "status DESK self" "$W/out" "ok(self)"
has "status X13 load" "$W/out" "50%"
has "status DESK_A blocked" "$W/out" "blocked      tailnet online; cannot be a test host: no ssh login for akunito"
has "status DESK_A_DEV blocked" "$W/out" "DESK_A_DEV  blocked      tailnet unknown; cannot be a test host: not installed"
has "status leases" "$W/out" "leases (VPS): 0"
has "status probe over ssh" "$W/ssh.log" "akunito@x13.test sh -s -- 603a358f"
hasnt "never ssh DESK_A" "$W/ssh.log" "100.64.0.11"
ok "pick: low load wins" "$(th pick)" 0
ok "pick DESK" "$(cat "$W/out")" DESK
ok "lease other on DESK" "$(th lease other DESK)" 0
ok "pick avoids leased DESK" "$(th pick --project mine; cat "$W/out")" "0"$'\n'"LAPTOP_X13"
has "pick reason" "$W/err" "other leases: other"
ok "status lists lease" "$(th status; grep -c '^  other ' "$W/out")" "0"$'\n'"1"
ok "lease mine (picked)" "$(th lease mine; cat "$W/out")" "0"$'\n'"LAPTOP_X13"
probe 0.10 16 17000000 "" yes unknown > "$W/probe.akunito@x13.test"
probe 0.01 32 40000000 "" yes device > "$W/probe.self"
ok "own lease sticks" "$(th pick --project mine; cat "$W/out")" "0"$'\n'"LAPTOP_X13"
ok "one line per project" "$(th lease mine DESK; grep -c '^mine ' "$W/vps/leases")" "0"$'\n'"1"
has "lease moved" "$W/vps/leases" "mine DESK "
ok "release mine" "$(th release mine)" 0
ok "released gone" "$(grep -c '^mine ' "$W/vps/leases")" 0
ok "lease DESK_A refused" "$(th lease mine DESK_A)" 1
has "DESK_A reason" "$W/err" "DESK_A cannot be a test host: no ssh login for akunito"
ok "lease DESK_A_DEV refused while not installed" "$(th lease mine deskadev)" 1
has "DESK_A_DEV reason" "$W/err" "DESK_A_DEV cannot be a test host: not installed"
has "pick lists DESK_A_DEV blocked" "$(th pick >/dev/null; echo "$W/err")" "DESK_A_DEV: blocked (not installed)"
ok "alias x13" "$(th lease mine x13; cat "$W/out")" "0"$'\n'"LAPTOP_X13"
ok "unknown host" "$(th lease mine NAS)" 64
ok "bad project" "$(th lease 'a b')" 64
ok "bad project chars" "$(th release '../x')" 64
ok "bad need" "$(th pick --need ios)" 64
ok "bad ttl" "$(th lease p --ttl 0)" 64
ok "ttl leading zero (octal)" "$(th lease p --ttl 08)" 64
ok "ttl leading zero 010" "$(th lease p DESK --ttl 010)" 64
before=$(stat -c '%i %Y' "$W/vps/leases")
sleep 1.1; th status > /dev/null
ok "list writes nothing when nothing expired" "$(stat -c '%i %Y' "$W/vps/leases")" "$before"
printf 'old DESK %s u@X %s\n' $(( $(date +%s) - 10 )) 1 >> "$W/vps/leases"
th status > /dev/null
hasnt "expired lease dropped" "$W/vps/leases" "old DESK"
cp "$W/vps/leases" "$W/leases.before"; chmod a-w "$W/vps"
ok "read-only store: lease = store error" "$(th lease ro DESK)" 5
has "store error line" "$W/err" "lease store error, no lease taken: ERR"
ok "read-only store: file intact" "$(cmp -s "$W/vps/leases" "$W/leases.before" && echo same || echo changed)" same
ok "read-only store: no tmp left" "$([ -e "$W/vps/leases.tmp" ] && echo yes || echo no)" no
ok "read-only store: release = 5" "$(th release mine)" 5
chmod u+w "$W/vps"

echo "== test-host needs and busy hosts"
reset_th
ok "android -> DESK" "$(th pick --need android; cat "$W/out")" "0"$'\n'"DESK"
hasnt "android, no lease: no holder named" "$W/err" "Realme held"
u_t=$(( $(date +%s) + 600 )); { probe 0.50 32 40000000 "" yes device 3; printf 'realme_holder=projP\nrealme_until=%s\n' "$u_t"; } > "$W/probe.self"
ok "android, phone leased: still DESK" "$(th pick --need android; cat "$W/out")" "0"$'\n'"DESK"
has "android pick names the holder" "$W/err" "Realme held by projP until $(date -d "@$u_t" +%H:%M): realme-check --wait"
ok "web pick" "$(th pick --need web)" 0
hasnt "web pick does not name it" "$W/err" "Realme held"
ok "status with a held phone" "$(th status)" 0
has "status names the holder" "$W/out" "Realme on DESK: held by projP until $(date -d "@$u_t" +%H:%M)"
reset_th
probe 0.50 32 40000000 "" yes absent > "$W/probe.self"
ok "android, Realme absent" "$(th pick --need android)" 1
has "android reason" "$W/err" "android(Realme absent)"
ok "X13 lacks android once" "$(grep -cx '  LAPTOP_X13: lacks android' "$W/err")" 1
has "needs printed trimmed" "$W/err" "for [android]"
reset_th; probe 0.10 32 40000000 "gaming-lock,gamescope" yes device > "$W/probe.self"
ok "gaming DESK -> X13" "$(th pick --need web; cat "$W/out")" "0"$'\n'"LAPTOP_X13"
has "gaming reason" "$W/err" "DESK: gaming (gaming-lock,gamescope)"
probe 0.10 16 17000000 "" no unknown > "$W/probe.akunito@x13.test"
ok "desktop: none" "$(th pick --need desktop)" 1
has "no sway reason" "$W/err" "desktop(no Sway session)"
ok "gpu: none (X13 lacks, DESK gaming)" "$(th pick --need gpu)" 1
reset_th; probe 0.10 32 40000000 "" yes device 85 > "$W/probe.self"
ok "gpu busy: none" "$(th pick --need gpu)" 1
has "gpu busy reason" "$W/err" "DESK: lacks gpu(busy 85%)"
ok "gpu busy does not block web" "$(th pick --need web; cat "$W/out")" "0"$'\n'"DESK"
has "status gpu column" "$(th status >/dev/null; echo "$W/out")" "85"
reset_th; probe 0.10 16 2000000 "" yes unknown > "$W/probe.akunito@x13.test"; probe 1.0 32 40000000 "" yes device > "$W/probe.self"
ok "low memory penalised" "$(th pick; cat "$W/out")" "0"$'\n'"DESK"
reset_th; touch "$W/down.akunito@x13.test"
ok "X13 unreachable: status" "$(th status)" 0
has "unreachable" "$W/out" "LAPTOP_X13  unreachable"
ok "X13 unreachable: pick" "$(th pick; cat "$W/out")" "0"$'\n'"DESK"
reset_th; sed -i 's/"Online":true},"b"/"Online":false},"b"/' "$W/ts.json"
ok "X13 offline" "$(th status)" 0
has "offline" "$W/out" "LAPTOP_X13  offline"
hasnt "no ssh to offline" "$W/ssh.log" "x13.test"
SELF=LAPTOP_X13; reset_th
probe 0.10 16 17000000 "" yes unknown > "$W/probe.self"
probe 0.10 32 40000000 "" yes device > "$W/probe.akunito@desk.test"
ok "from X13: DESK probed over ssh" "$(th pick --need android; cat "$W/out")" "0"$'\n'"DESK"
has "ssh to desk" "$W/ssh.log" "akunito@desk.test sh -s"
SELF=DESK

echo "== test-host DESK_A_DEV (installed): only when the box runs it"
HOSTS0=$HOSTS
HOSTS="DESK|akunito@desk.test|100.64.0.5|web,android,desktop,gpu|
LAPTOP_X13|akunito@x13.test|100.64.0.8|web,desktop|
DESK_A||100.64.0.11|web,desktop,gpu|no ssh login for akunito
DESK_A_DEV|akunito@dev.test|100.64.0.21|web,desktop,gpu||nixosakudev"
devts() { # devts DESK_A_ONLINE DEV_ONLINE
  echo '{"Self":{"TailscaleIPs":["100.64.0.5"],"Online":true},"Peer":{"a":{"TailscaleIPs":["100.64.0.8"],"Online":true},"b":{"TailscaleIPs":["100.64.0.11"],"Online":'"$1"'},"c":{"TailscaleIPs":["100.64.0.21"],"Online":'"$2"'}}}' > "$W/ts.json"
}
reset_th; devts true false
probe 3.0 32 40000000 "" yes device > "$W/probe.self"; probe 2.0 16 17000000 "" yes unknown > "$W/probe.akunito@x13.test"
ok "box in Aga's OS: status" "$(th status)" 0
has "DESK_A_DEV offline" "$W/out" "DESK_A_DEV  offline"
hasnt "never ssh DESK_A_DEV while offline" "$W/ssh.log" "dev.test"
hasnt "never ssh DESK_A (installed case)" "$W/ssh.log" "100.64.0.11"
ok "box in Aga's OS: pick skips it" "$(th pick --need gpu; cat "$W/out")" "0"$'\n'"DESK"
reset_th; devts false true
{ probe 0.10 16 30000000 "" yes unknown; echo hostname=nixosakudev; } > "$W/probe.akunito@dev.test"
probe 3.0 32 40000000 "" yes device > "$W/probe.self"
ok "box in DESK_A_DEV: pick gpu" "$(th pick --need gpu; cat "$W/out")" "0"$'\n'"DESK_A_DEV"
has "probe over ssh to DESK_A_DEV" "$W/ssh.log" "akunito@dev.test sh -s -- 603a358f"
ok "lease DESK_A_DEV by alias" "$(th lease mine deskadev; cat "$W/out")" "0"$'\n'"DESK_A_DEV"
reset_th; devts true true
{ probe 0.10 16 30000000 "" no unknown; echo hostname=nixosagadesk; } > "$W/probe.akunito@dev.test"
ok "wrong OS answers: status" "$(th status)" 0
has "other-os line" "$W/out" "DESK_A_DEV  other-os     answered as nixosagadesk, not nixosakudev"
ok "wrong OS answers: never picked" "$(th pick --need web; cat "$W/out")" "0"$'\n'"DESK"
has "other-os reason" "$W/err" "DESK_A_DEV: other-os"
probe 0.10 16 30000000 "" yes unknown > "$W/probe.akunito@dev.test"
ok "no hostname in the answer = other-os" "$(th pick --need web; cat "$W/out")" "0"$'\n'"DESK"
has "other-os none" "$(th status >/dev/null; echo "$W/out")" "answered as none"

# The fixtures above keep DESK_A blocked (its state before AINF-714) to cover the blocked path; the default list now
# has it as a gpu-only host reached as akunito (sshKeys on DESK_A), hostname-checked against DESK_A_DEV.
echo "== test-host DESK_A as akunito (AINF-714): gpu only, Aga's games block it"
has "nix default: DESK_A reached as akunito, gpu only, onlyNeeds" "$src/test-automation.nix" '{ name = "DESK_A"; ssh = "${u}@100.64.0.11"; ip = "100.64.0.11"; caps = "gpu"; blocked = ""; hostname = "nixosagadesk"; onlyNeeds = true; }'
has "nix hostsSpec carries onlyNeeds as field 7" "$src/test-automation.nix" '|${lib.optionalString (h.onlyNeeds or false) "1"}'
HOSTS="DESK|akunito@desk.test|100.64.0.5|web,android,desktop,gpu|
LAPTOP_X13|akunito@x13.test|100.64.0.8|web,desktop|
DESK_A|akunito@deska.test|100.64.0.11|gpu||nixosagadesk|1
DESK_A_DEV|||web,desktop,gpu|not installed|nixosakudev"
deska() { { probe "$@"; echo hostname=nixosagadesk; } > "$W/probe.akunito@deska.test"; }
reset_th; deska 0.20 16 20000000 "" no unknown 2
probe 0.10 32 40000000 "gamescope" yes device > "$W/probe.self"
ok "DESK gaming: gpu -> DESK_A" "$(th pick --need gpu; cat "$W/out")" "0"$'\n'"DESK_A"
has "probe over ssh to DESK_A as akunito" "$W/ssh.log" "akunito@deska.test sh -s -- 603a358f"
rm -f "$W/ssh.log"
ok "DESK gaming: web -> X13, not DESK_A" "$(th pick --need web; cat "$W/out")" "0"$'\n'"LAPTOP_X13"
has "DESK_A lacks web" "$W/err" "DESK_A: lacks web (onlyNeeds"
hasnt "web: no ssh to DESK_A" "$W/ssh.log" "deska.test"
ok "desktop never DESK_A" "$(th pick --need desktop; cat "$W/out")" "0"$'\n'"LAPTOP_X13"
has "DESK_A lacks desktop" "$W/err" "DESK_A: lacks desktop"
ok "gpu+web: not DESK_A" "$(th pick --need gpu --need web)" 1
has "gpu+web: DESK_A lacks web" "$W/err" "DESK_A: lacks web (onlyNeeds"
hasnt "gpu+web: no ssh to DESK_A" "$W/ssh.log" "deska.test"
# F1/F2 (audit 2026-12-14): DESK_A idle and least loaded, yet no-need requests never pick nor probe it
reset_th; deska 0.01 16 40000000 "" no unknown 0
probe 4.0 32 40000000 "" yes device > "$W/probe.self"; probe 8.0 16 17000000 "" yes unknown > "$W/probe.akunito@x13.test"
ok "pick without --need: never DESK_A" "$(th pick; cat "$W/out")" "0"$'\n'"DESK"
has "no-need reason" "$W/err" "DESK_A: no --need (onlyNeeds"
ok "lease P without host or need: never DESK_A" "$(th lease nn; cat "$W/out")" "0"$'\n'"DESK"
ok "status" "$(th status)" 0
has "status: DESK_A not probed" "$W/out" "DESK_A      not-probed   tailnet online; not probed (onlyNeeds: only for --need gpu)"
hasnt "status/pick/lease without need: no ssh to DESK_A" "$W/ssh.log" "deska.test"
ok "explicit lease DESK_A works" "$(th lease nn DESK_A; cat "$W/out")" "0"$'\n'"DESK_A"
hasnt "explicit lease: no probe" "$W/ssh.log" "deska.test"
th release nn > /dev/null
ok "--need gpu: DESK_A least loaded wins" "$(th pick --need gpu; cat "$W/out")" "0"$'\n'"DESK_A"
has "--need gpu probes DESK_A" "$W/ssh.log" "akunito@deska.test sh -s -- 603a358f"
reset_th; deska 0.20 16 20000000 "steam-game" no unknown 10
probe 0.10 32 40000000 "gamescope" yes device > "$W/probe.self"
ok "Aga gaming: no gpu host" "$(th pick --need gpu)" 1
has "DESK_A gaming reason" "$W/err" "DESK_A: gaming (steam-game)"
reset_th; { probe 0.20 16 20000000 "" no unknown; echo hostname=nixosakudev; } > "$W/probe.akunito@deska.test"
has "DESK_A answering as DESK_A_DEV = other-os" "$(th pick --need gpu >/dev/null; echo "$W/err")" "DESK_A: other-os"
HOSTS=$HOSTS0

echo "== test-host with the VPS down or broken"
reset_th; touch "$W/down.akunito@100.64.0.6"
ok "status still works" "$(th status)" 0
has "store unreachable line" "$W/out" "VPS lease store unreachable"
ok "pick still works" "$(th pick; cat "$W/out")" "0"$'\n'"DESK"
has "pick says leases unknown" "$W/err" "leases unknown"
ok "lease refuses" "$(th lease p)" 3
ok "lease host refuses" "$(th lease p DESK)" 3
ok "release refuses" "$(th release p)" 3
reset_th; touch "$W/vps.broken"
ok "broken store: status" "$(th status)" 0
has "broken store line" "$W/out" "VPS lease store error: ERR cannot create"
ok "broken store: lease = 5" "$(th lease p)" 5
ok "broken store: lease host = 5" "$(th lease p DESK)" 5
ok "broken store: release = 5" "$(th release p)" 5

echo
echo "test-automation-test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
