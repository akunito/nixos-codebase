#!/usr/bin/env bash
# autoSystemDeploy-recheck.sh — second pass of the staged lock rollout (AINF-637, docs/akunito/plans/lock-rollout.md §3.4).
# Runs as root from autoSystemDeploy-recheck.timer (hourly, system/security/auto-deploy.nix). Once this node's phase for
# its lock (lock-status.json, written by scripts/lock-phase.py) has been "deployed" for AUTODEPLOY_RECHECK_AFTER_HOURS,
# the smoke suite runs again under a sleep inhibitor, inside AUTODEPLOY_RECHECK_WINDOW ("HH:MM-HH:MM", empty = any time).
# Failed units count only if they were not failed before the switch and failed at/after the deploy (FAILED_SINCE).
#   green → confirmed (lock-phase.py, forward-only)   red → suspect + ONE Telegram line per lock, retried every hour
#   rc 2 (network degraded) → nothing decided
# Never rolls back, never touches the checkout or the lock: the next ring waits until a human acts (plan decision 3).
#   $1 = dotfiles dir
# Paths and the clock are overridable (AUTODEPLOY_STATE_DIR, _LOG_DIR, _NOTIFY, _TEXTFILE_DIR, _CURRENT_SYSTEM,
# _LOCK_PHASE_PY, _SUITE, _CLOCK_HM) for scripts/tests/autodeploy-test.sh only; the unit never sets them.
set -u
SCRIPT_DIR=${1:?dotfiles dir}
# The owner is told by the unit, and what is theirs is read as them (autoSystemDeploy.sh)
OWNER=${AUTODEPLOY_OWNER:-$(stat -c %U "$SCRIPT_DIR")}; [ "$(id -u "$OWNER" 2>/dev/null || echo 0)" != 0 ] || { echo "the checkout's owner cannot be '$OWNER'"; exit 1; }
# runuser of the active system (2026-12-14, autoSystemDeploy.sh ru): this unit's own PATH is that of the system it came with
RU=${AUTODEPLOY_CURRENT_SYSTEM:-/run/current-system}/sw/bin/runuser; [ -x "$RU" ] || RU=runuser
owner_cat() { "$RU" -u "$OWNER" -- timeout 10 head -c 65536 -- "$1" 2>/dev/null; }
OWNER_HOME=$(getent passwd "$OWNER" | cut -d: -f6)
PROFILE=$(owner_cat "$SCRIPT_DIR/.active-profile" || true); [[ "$PROFILE" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "no .active-profile"; exit 0; }
STATE=${AUTODEPLOY_STATE_DIR:-/var/lib/auto-deploy}
LOG_DIR=${AUTODEPLOY_LOG_DIR:-$OWNER_HOME/.local/state/dotfiles}
NOTIFY=${AUTODEPLOY_NOTIFY:-/run/current-system/sw/bin/infra-notify}
TEXTFILE_DIR=${AUTODEPLOY_TEXTFILE_DIR:-/var/lib/prometheus-node-exporter/textfile}
CUR_SYS=${AUTODEPLOY_CURRENT_SYSTEM:-/run/current-system}
LOCK_PHASE_PY=${AUTODEPLOY_LOCK_PHASE_PY:-$(dirname "$(readlink -f "$0")")/lock-phase.py}
SUITE=${AUTODEPLOY_SUITE:-$(dirname "$(readlink -f "$0")")/post-deploy-check.sh}
AFTER_H=${AUTODEPLOY_RECHECK_AFTER_HOURS:-}; WINDOW=${AUTODEPLOY_RECHECK_WINDOW:-}
SF=$STATE/lock-status.json
log() { echo "recheck $PROFILE: $*"; }
tg() { [ -x "$NOTIFY" ] && "$NOTIFY" send "$1" >/dev/null 2>&1 || true; }
[[ "$AFTER_H" =~ ^[0-9]+$ ]] || { log "AUTODEPLOY_RECHECK_AFTER_HOURS unset or not a number — off"; exit 0; }

# lock, phase, deploy ts (older records: ts), pre-switch failed system/user units (comma-free unit names, space-joined)
read_status() { python3 -c '
import json,sys
d=json.load(open(sys.argv[1]))
print(d.get("lock_sha") or "-", d.get("phase") or "-", int(d.get("deploy_ts") or d.get("ts") or 0), d.get("rev") or "-")
print(" ".join(d.get("pre_failed_system") or []))
print(" ".join(d.get("pre_failed_user") or []))
print("1 "+" ".join(d["pre_up"]) if isinstance(d.get("pre_up"),list) else "0")' "$SF" 2>/dev/null; }
{ read -r LOCK PHASE DTS REV; read -r PRE_SYS_UNITS; read -r PRE_USER_UNITS; read -r HAS_PRE_UP PRE_UP_KEYS; } < <(read_status) || true
# the deploy's own pre-switch probe: what was already down before it stays a warn here (a record without it: crit)
if [ "${HAS_PRE_UP:-0}" = 1 ]; then export PRE_UP=${PRE_UP_KEYS:-}; else unset PRE_UP; fi
[ -n "${LOCK:-}" ] || { log "no lock phase in $SF — nothing to recheck"; exit 0; }
case "$PHASE" in deployed|suspect) ;; *) log "lock ${LOCK:0:8} is $PHASE — nothing to recheck"; exit 0 ;; esac
# the lock running here must still be the one the phase is about (a later -b deploy or a hand deploy of another lock)
RLOCK=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("lock_sha") or "-")' <(owner_cat "$LOG_DIR/last-deploy.json") 2>/dev/null || echo -)
[ "$RLOCK" = "$LOCK" ] || { log "running lock ${RLOCK:0:8} is not the phase's ${LOCK:0:8} — not rechecking"; exit 0; }
NOW=$(date +%s)
if [ "$PHASE" = deployed ] && [ $((NOW - DTS)) -lt $((AFTER_H * 3600)) ]; then
    log "lock ${LOCK:0:8} deployed $(( (NOW - DTS) / 60 )) min ago — second pass after ${AFTER_H} h"; exit 0
fi
if [ -n "$WINDOW" ]; then
    hm=${AUTODEPLOY_CLOCK_HM:-$(date +%H%M)}; from=${WINDOW%-*}; to=${WINDOW#*-}; from=${from/:/}; to=${to/:/}
    if [ "$((10#$hm))" -lt "$((10#$from))" ] || [ "$((10#$hm))" -gt "$((10#$to))" ]; then log "outside the window $WINDOW — later"; exit 0; fi
fi
# a deploy running now (shared pid lock, or its units) would make the suite judge a half-switched system
deploying() {
    local pid s
    pid=$(owner_cat "$SCRIPT_DIR/.git/deploy.lock" | cut -d' ' -f1)
    [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null && return 0
    for s in $(systemctl show -P ActiveState autoSystemDeploy.service autoSystemDeploy-now.service 2>/dev/null); do
        [ "$s" = inactive ] || [ "$s" = failed ] || return 0
    done
    return 1
}
deploying && { log "a deploy is running — next hour"; exit 0; }
SYS0=$(readlink -f "$CUR_SYS"); SF0=$(cat "$SF")

log "second pass for lock ${LOCK:0:8} ($PHASE since $(date -d "@$DTS" '+%F %T'))"
OUT=$STATE/recheck.out
# sleep inhibitor (plan §3.4): logind refuses a suspend while a block inhibitor is held unless the caller explicitly
# overrides it (systemd 260 docs, per the phase-4 audit; not measured here). nas-suspend then re-arms its 30-min retry.
systemd-inhibit --what=sleep --who=autoSystemDeploy-recheck --why="lock ${LOCK:0:8} second pass" --mode=block \
    env DOTFILES_DIR="$SCRIPT_DIR" DOTFILES_OWNER="$OWNER" PRE_FAILED_UNITS="$PRE_SYS_UNITS" PRE_FAILED_USER="$PRE_USER_UNITS" FAILED_SINCE="$DTS" \
    bash "$SUITE" --profile "$PROFILE" > "$OUT" 2>&1
rc=$?
cat "$OUT"
# the result is only about the system it looked at: a deploy that started meanwhile (or a new phase) voids it
if [ "$(readlink -f "$CUR_SYS")" != "$SYS0" ] || [ "$(cat "$SF" 2>/dev/null)" != "$SF0" ] || deploying; then
    log "the system or its lock phase changed during the pass — result dropped"; exit 0
fi
metric() {
    [ -d "$TEXTFILE_DIR" ] || return 0
    { echo "# HELP nixos_autodeploy_recheck_result Last second pass: 1 green, 0 red, 2 network degraded"; echo "# TYPE nixos_autodeploy_recheck_result gauge"
      echo "nixos_autodeploy_recheck_result $1"
      echo "# HELP nixos_autodeploy_recheck_timestamp Unix time of the last second pass that ran the suite"; echo "# TYPE nixos_autodeploy_recheck_timestamp gauge"
      echo "nixos_autodeploy_recheck_timestamp $(date +%s)"; } > "$TEXTFILE_DIR/autodeploy_recheck.prom.tmp" && mv "$TEXTFILE_DIR/autodeploy_recheck.prom.tmp" "$TEXTFILE_DIR/autodeploy_recheck.prom"
}
# sets PHASE_OUT; true only when the record now says $1 (written, or already $1): a refused write sends nothing
phase() {
    PHASE_OUT=$(python3 "$LOCK_PHASE_PY" "$SF" "$TEXTFILE_DIR" "$PROFILE" "$LOCK" "$1" "$REV" 2>&1) || PHASE_OUT="lock phase $1 NOT written: $PHASE_OUT"
    [[ "$PHASE_OUT" == "lock phase $1 for "* && "$PHASE_OUT" != *refused* ]] || [[ "$PHASE_OUT" == "lock phase stays $1 "* ]]
}
STAMP=$STATE/recheck-suspect   # the lock whose suspect line went out: one Telegram line per lock, not one per hour
case "$rc" in
    0)  ok=0; phase confirmed && ok=1; log "green — $PHASE_OUT"; metric 1
        if [ "$ok" = 1 ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$LOCK" ]; then
            tg "<b>second pass $PROFILE</b>: lock ${LOCK:0:8} green again — confirmed"; rm -f "$STAMP"
        fi ;;
    2)  log "network degraded — nothing decided, next hour"; metric 2 ;;
    *)  # cut before escaping (Telegram's 4096-char cap; an escaped entity must not be split)
        fails=$(sed -n 's/^  FAIL   //p' "$OUT" | tr '\n' ';' | sed 's/;$//; s/;/; /g')
        [ "${#fails}" -le 1000 ] || fails="${fails:0:1000} … (cut, journalctl -u autoSystemDeploy-recheck)"
        fails=$(printf '%s' "$fails" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')
        ok=0; phase suspect && ok=1; log "red (${fails:-suite exit $rc}) — $PHASE_OUT"; metric 0
        if [ "$ok" = 1 ] && [ "$(cat "$STAMP" 2>/dev/null)" != "$LOCK" ]; then
            tg "<b>second pass $PROFILE</b>: lock ${LOCK:0:8} SUSPECT — ${fails:-suite exit $rc}. No rollback; retried hourly, the next ring waits."
            echo "$LOCK" > "$STAMP"
        fi ;;
esac
exit 0
