#!/usr/bin/env bash
# autoSystemDeploy.sh — deploy origin/main on this node without a human (AINF-505 phase 3, v2 §7).
# Runs as root from system/security/auto-deploy.nix. Never bumps the lock (the farm does, on Fridays).
#   $1 = dotfiles dir   $2 = extra install flags (e.g. "-d")   $3 = "dry-run" to stop before the switch
# Forced run ("deploy now", AINF-509): autoSystemDeploy-now.service via `sudo dotfiles-deploy-now` sets
# AUTODEPLOY_FORCE=1 (+ REDEPLOY / REQUIRE_FARM=0 / MODE / BY from its env file): no laptop gate, passes a
# cooldown stamp (removed only on a green deploy), every outcome to Telegram, same guards/farm wait/rollback.
# Sequence: fetch origin main (read-only deploy key of this host) → refuse if the checkout has local
# commits or changes beyond system/hardware-configuration.nix → reset --hard to the fetched main →
# nothing to do if that rev is already deployed → wait for the farm to have built it (status index) →
# hardware-config regen with the autoSystemUpdate guards → wait for running database dumps → nixos-rebuild switch →
# home-manager as the owner → post-deploy-check.sh → on failure: switch back to the system that was running before
# the switch, re-check, Telegram, cooldown stamp (no further auto deploy until a human removes it).
# Stateful upgrades (AINF-637 plan §6): the closure diff running → built names the watched services whose version moves
# (deploy note), gitea/vaultwarden/grafana/headscale are snapshotted first, the rollback message warns that their data may
# not go back, and warn-once notes report PostgreSQL collation drift, MariaDB tables behind the server and migration lines.
# Root runs this from the Nix store with its helpers beside it ($LIB), never from the checkout, which the deploy user owns
# (AINF-675): the version that runs is that of the running system. What is in the user's home is only read and written as
# them (as_owner), and what they can write is checked before root uses it. Still theirs to choose: what gets BUILT
# (the checkout itself), until root has one of its own. So a fix to this script does not deploy itself: if the one of the
# running system is broken, the way back is ./install.sh on the node.
# Paths are overridable (AUTODEPLOY_LIB, _STATE_DIR, _KEY, _NOTIFY, _LOG_DIR, _SYSTEM_PROFILE, _CURRENT_SYSTEM, _HM,
# _TEXTFILE_DIR, _SNAPSHOT_DIR, _BOOTED_SYSTEM) for scripts/tests/autodeploy-test.sh only; the units never set them.
set -u
SCRIPT_DIR=${1:?dotfiles dir}; INSTALL_FLAGS=${2:-}; MODE=${3:-${AUTODEPLOY_MODE:-}}
FORCE=${AUTODEPLOY_FORCE:-0}; REDEPLOY=${AUTODEPLOY_REDEPLOY:-0}; BY=${AUTODEPLOY_BY:-root}
LIB=${AUTODEPLOY_LIB:-$(dirname "$(readlink -f "$0")")}
# told by the unit: who owns the checkout is for them to say (a bindfs of theirs, with allow_other, says root)
OWNER=${AUTODEPLOY_OWNER:-$(stat -c %U "$SCRIPT_DIR")}; [ "$(id -u "$OWNER" 2>/dev/null || echo 0)" != 0 ] || { echo "the checkout's owner cannot be '$OWNER'"; exit 1; }
OWNER_HOME=$(getent passwd "$OWNER" | cut -d: -f6)
# runuser (PAM, in process) always from the ACTIVE system, never from this unit's PATH: that util-linux is the closure that started
# the deploy, and after a switch across a glibc bump it dlopens the new /etc/pam.d's pam_unix.so → "version GLIBC_2.43 not found …
# runuser: cannot open session" (VPS 2026-12-14, 26.05 → 26.11: home-manager failed, the suite's owner checks went red, false
# rollback). /run/current-system is root's and follows the switch and the rollback, so binary and PAM config match once an
# activation has finished (none of these calls runs inside one).
CUR_SYS=${AUTODEPLOY_CURRENT_SYSTEM:-/run/current-system}
ru_path() { local r=$CUR_SYS/sw/bin/runuser; [ -x "$r" ] || r=runuser; printf '%s' "$r"; } # for timeout, which cannot run a function
ru() { local r=$CUR_SYS/sw/bin/runuser; [ -x "$r" ] || r=runuser; "$r" "$@"; }
as_owner() { ru -u "$OWNER" -- "$@"; }
owner_cat() { as_owner timeout 10 head -c 65536 -- "$1" 2>/dev/null; } # not for ever (a FIFO), nor without end
PROFILE=$(owner_cat "$SCRIPT_DIR/.active-profile" || true); [ -n "$PROFILE" ] || { echo "no .active-profile"; exit 1; }
# it goes into a Nix expression that root evaluates
[[ "$PROFILE" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "not a profile name in .active-profile"; exit 1; }
STATE=${AUTODEPLOY_STATE_DIR:-/var/lib/auto-deploy}; mkdir -p "$STATE"
KEY=${AUTODEPLOY_KEY:-/var/lib/dotfiles-deploy/id_ed25519}
SYS_PROFILE=${AUTODEPLOY_SYSTEM_PROFILE:-/nix/var/nix/profiles/system}
TEXTFILE_DIR=${AUTODEPLOY_TEXTFILE_DIR:-/var/lib/prometheus-node-exporter/textfile}
FARM_URL=${AUTODEPLOY_FARM_URL:-https://farm.local.akunito.com/index.json}; FARM_IP=${AUTODEPLOY_FARM_IP:-100.64.0.6}
REQUIRE_FARM=${AUTODEPLOY_REQUIRE_FARM:-1}
# forced: the farm builds a commit in ~2-4 min; a human waiting 40 min means something is wrong
FARM_WAIT_MAX=${AUTODEPLOY_FARM_WAIT_MAX:-$([ "$FORCE" = 1 ] && echo 1200 || echo 2400)}
FARM_PROFILE=${AUTODEPLOY_FARM_PROFILE:-$PROFILE} # LAPTOP_YOGA is not built by the farm: it trusts LAPTOP_A's build
# Laptop mode (retry timer, v2 §1.1): deploy only when main's flake.lock differs from the deployed one or the last
# deploy is older than MIN_AGE_DAYS, so the every-few-hours retry does not chase every commit of the day.
LAPTOP=${AUTODEPLOY_LAPTOP:-0}; MIN_AGE_DAYS=${AUTODEPLOY_MIN_AGE_DAYS:-6}
# Staged lock rollout (AINF-637): off|log|enforce; rings that must have proven main's lock; hours main's lock must be old
LOCK_GATE=${AUTODEPLOY_LOCK_GATE:-off}; LOCK_AFTER=${AUTODEPLOY_LOCK_AFTER:-}; LOCK_MIN_AGE_H=${AUTODEPLOY_LOCK_MIN_AGE_HOURS:-0}
# `dotfiles-deploy-now --accept-lock <sha>` (forced runs only): Diego lets this node take that one lock past an enforce hold
ACCEPT_LOCK=${AUTODEPLOY_ACCEPT_LOCK:-}
# enforce: a held laptop-mode node stays silent this many days per lock, then one Telegram line (plan §3.3); servers say it at once
GATE_QUIET_DAYS=${AUTODEPLOY_GATE_QUIET_DAYS:-$([ "${AUTODEPLOY_LAPTOP:-0}" = 1 ] && echo 7 || echo 0)}
VIA=autoSystemDeploy; [ "$FORCE" = 1 ] && VIA=deploy-now
NOTIFY=${AUTODEPLOY_NOTIFY:-/run/current-system/sw/bin/infra-notify}
GIT=$(command -v git || echo /run/current-system/sw/bin/git)
# The user's directory (last-deploy.json, read by waybar and install.sh): only ever touched as them. Root's log is in $STATE.
LOG_DIR=${AUTODEPLOY_LOG_DIR:-$OWNER_HOME/.local/state/dotfiles}; as_owner mkdir -p "$LOG_DIR"
install -d -m 0700 "$STATE/log"; LOG="$STATE/log/autodeploy-$PROFILE-$(date +%Y%m%d-%H%M%S).log"
find "$STATE/log" -maxdepth 1 -name 'autodeploy-*.log' -mtime +90 -delete
exec > >(tee -a "$LOG") 2>&1
T0=$(date +%s)
log() { echo "[$(date '+%F %T')] $*"; }
tg() { [ -x "$NOTIFY" ] && "$NOTIFY" send "$1" >/dev/null 2>&1 || true; }
tgq() { [ "$LAPTOP" = 1 ] && [ "$FORCE" != 1 ] || tg "$1"; } # routine skips: silent on laptops (retried every few hours, often off-tailnet or mid-work)
# ServerAlive*: ConnectTimeout only bounds the TCP connect. YOGA 2026-11-22: the boot-time run's fetch connected while
# Wi-Fi/tailnet were settling and then sat in git-upload-pack with a dead connection for 5+ min (nothing bounded it short
# of the unit's 3 h TimeoutStartSec; every deploy kick absorbed meanwhile). 15 s idle + 4 unanswered probes → ssh gives up
# after ~60-75 s (keepalives are answered by the ssh server, so a slow live fetch survives); the loop retries.
gitk() { as_owner env GIT_SSH_COMMAND="ssh -i $KEY -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4" "$GIT" -C "$SCRIPT_DIR" "$@"; }
# The generation the profile points at (not the highest-numbered one: after a rollback that is the bad one).
current_generation() { local l; l=$(readlink "$SYS_PROFILE" 2>/dev/null) || return 0; l=${l##*/}; l=${l#"${SYS_PROFILE##*/}"-}; l=${l%-link}; [[ "$l" =~ ^[0-9]+$ ]] && echo "$l"; }
gen_of() { # $1 = store path → a generation number whose link resolves to it (the profile's own first)
    local l g=""
    [ "$(readlink -f "$SYS_PROFILE")" = "$1" ] && { current_generation; return 0; }
    for l in "$SYS_PROFILE"-*-link; do [ "$(readlink -f "$l")" = "$1" ] && { g=${l%-link}; g=${g##*-}; }; done
    echo "$g"
}
# Point the system profile at PRE_SYS again without activating anything: a generation that already holds it, else a new one.
# Design choice: a PRE_SYS activated with `nixos-rebuild test` has no generation, so --set makes it the boot default.
restore_profile() {
    [ "$(readlink -f "$SYS_PROFILE")" = "$PRE_SYS" ] && return 0
    local g; g=$(gen_of "$PRE_SYS")
    if [ -n "$g" ]; then nix-env -p "$SYS_PROFILE" --switch-generation "$g" >/dev/null; else nix-env -p "$SYS_PROFILE" --set "$PRE_SYS" >/dev/null; fi
    [ "$(readlink -f "$SYS_PROFILE")" = "$PRE_SYS" ] || { log "could not point $SYS_PROFILE back at $PRE_SYS"; return 1; }
    log "system profile back on $PRE_SYS (gen $(current_generation))"
}
NOTES=(); INFO=()   # NOTES make the status warn; INFO (stateful versions) rides along in the note without changing it
notes() { local n out=""; for n in "${NOTES[@]}" "${INFO[@]}"; do out+="${out:+; }$n"; done; echo "$out"; }
notify_deploy() {
    [ -x "$NOTIFY" ] || return 0
    local args=(deploy --status "$1" --profile "$PROFILE" --duration "$(( $(date +%s) - T0 ))" --gen-before "$PRE_GEN" --gen-after "$(current_generation)" \
        --commit "$(as_owner "$GIT" -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null)" --by "$BY" --via "$VIA")
    # Telegram caps a message at 4096 chars: cut the plain note (infra-notify escapes it afterwards, so no tag is split)
    local n=${2:-}; [ "${#n}" -le 1500 ] || n="${n:0:1500} … (cut, see the log)"
    [ -n "$n" ] && args+=(--note "$n — log: $LOG")
    "$NOTIFY" "${args[@]}" || true
}
# Units whose ActiveState says they are running. A running Type=oneshot is "activating", for which
# `systemctl is-active` returns 3 (measured in this repo, system/app/nas-services.nix): test the ACTIVE column.
busy_units() { systemctl list-units --plain --no-legend --all "$@" 2>/dev/null | awk '$3=="activating"||$3=="deactivating"||$3=="reloading"||($3=="active"&&$4!="exited"){printf "%s ",$1}'; }
metrics() { # nixos_autodeploy_* for Prometheus
    local d=$TEXTFILE_DIR; [ -d "$d" ] || return 0
    { echo "# HELP nixos_autodeploy_last_run_timestamp Unix time of the last autoSystemDeploy run"; echo "# TYPE nixos_autodeploy_last_run_timestamp gauge"; echo "nixos_autodeploy_last_run_timestamp $(date +%s)"
      echo "# HELP nixos_autodeploy_last_status 1 ok, 0 failed/rolled back, 2 skipped"; echo "# TYPE nixos_autodeploy_last_status gauge"; echo "nixos_autodeploy_last_status $1"
      echo "# HELP nixos_autodeploy_cooldown 1 while a rollback stamp blocks further auto deploys"; echo "# TYPE nixos_autodeploy_cooldown gauge"; echo "nixos_autodeploy_cooldown $([ -f "$STATE/cooldown" ] && echo 1 || echo 0)"
    } > "$d/autodeploy.prom.tmp" && mv "$d/autodeploy.prom.tmp" "$d/autodeploy.prom"
}
write_last_deploy() { # "warn<notes>", no separator, like install.sh's "warn$DEPLOY_WARN": the waybar tooltip prints status[4:]
    local f="$LOG_DIR/last-deploy.json" s=$1; [ "$s" = warn ] && s="warn$(notes | tr -d '"\134')"
    set -- "$s"
    printf '{"profile":"%s","rev":"%s","lock_sha":"%s","generation":"%s","ts":%s,"status":"%s","source":"autoSystemDeploy"}\n' \
        "$PROFILE" "$(as_owner "$GIT" -C "$SCRIPT_DIR" rev-parse HEAD)" "$(as_owner "$GIT" -C "$SCRIPT_DIR" hash-object flake.lock)" "$(current_generation)" "$(date +%s)" "$1" |
        as_owner sh -c 'rm -f "$1.tmp"; cat > "$1.tmp" && mv "$1.tmp" "$1"' _ "$f" || log "could not write $f: the next run will not know this one"
}
skip() { log "skip: $1"; metrics 2; exit 0; }
farm_index() { curl -sf -m 5 --resolve "$(echo "$FARM_URL" | sed -E 's#https?://([^/]+)/.*#\1#'):443:$FARM_IP" "$FARM_URL" 2>/dev/null; }
# Gate decision for main's lock from the farm's rollout record (plan §3.1/§3.3): one log line + autodeploy_gate.prom.
# Holds when the lock moved and: the index is unreachable (fail closed), the record describes another lock, main reverted
# the lock this node runs (dlock = the reverted lock; other nodes pass a revert to a proven lock, and a revert to a lock that
# was never proven is judged like a new lock whose rings are unknown), a LOCK_AFTER ring is not
# confirmed/n/a (forced: deployed is enough), or the lock is younger than the minimum age (scheduled runs). A record in
# state "done" passes (every ring proven; also the bootstrap record).
# The gate runs before the farm wait, so a node can fetch a lock commit before the farm's poll has opened its record: in
# enforce mode a record for another lock is polled (30 s) within the farm wait's own FARM_WAIT_MAX budget.
gate_decision() { # prints "hold|pass reason" for main's lock from the farm index
    farm_index | python3 -c '
import json,sys,time
lock,after,force,minage,dlock=sys.argv[1],sys.argv[2].split(),sys.argv[3]=="1",float(sys.argv[4]),sys.argv[5]
def out(d,r): print(d,r); sys.exit(0)
try: r=json.load(sys.stdin).get("rollout")
except Exception: out("hold","farm index unreachable (fail closed)")
if not isinstance(r,dict) or not r.get("lock_sha"): out("hold","no rollout record in the farm index (fail closed)")
if r["lock_sha"]!=lock: out("hold","the rollout record describes lock %s, main has %s" % (r["lock_sha"][:8],lock[:8]))
age=(time.time()-float(r.get("first_seen") or 0))/3600
if r.get("mode")=="revert":
    # main went back to the previous lock: a node that runs the reverted one keeps it (a downgrade can meet a forward-only
    # migration). Any other node moves onto the previous lock — freely only when it was proven ("done") before the bump that
    # was reverted (prev_state, D1); a lock that was never proven gets the normal rules with every ring unknown.
    bad=str((r.get("reverted") or {}).get("lock") or r.get("prev_lock_sha") or "")
    if bad and dlock==bad: out("hold","main reverted lock %s to %s; this node runs %s and keeps it (--accept-lock %s takes it back)" % (bad[:8],lock[:8],bad[:8],lock[:12]))
    if r.get("prev_state")=="done": out("pass","main reverted lock %s to %s (proven); this node moves onto it" % (bad[:8] or "?",lock[:8]))
    if after: out("hold","main reverted lock %s to %s, which was never proven (ring %s unknown for it)" % (bad[:8] or "?",lock[:8],after[0]))
    if not force and age<minage: out("hold","main reverted lock %s to %s, which was never proven, first seen %.1f h ago (< %g h)" % (bad[:8] or "?",lock[:8],age,minage))
    out("pass","main reverted lock %s to %s (never proven; no ring gates this node)" % (bad[:8] or "?",lock[:8]))
if r.get("state")!="done":
    ok={"confirmed","n/a"}|({"deployed"} if force else set())
    for p in after:
        ph=((r.get("rings") or {}).get(p) or {}).get("phase","pending")
        if ph not in ok: out("hold","ring %s is %s for lock %s" % (p,ph,lock[:8]))
if not force and age<minage: out("hold","lock %s first seen %.1f h ago (< %g h)" % (lock[:8],age,minage))
out("pass","lock %s: %s, %.1f h old" % (lock[:8],"rollout done" if r.get("state")=="done" else "rings "+(" ".join(after) or "(none)")+" ok",age))
' "$NLOCK" "$LOCK_AFTER" "$FORCE" "$LOCK_MIN_AGE_H" "$dlock" 2>/dev/null || echo "hold gate evaluation failed (fail closed)"
}
lock_gate() {
    local dec reason gw=0 acc=""
    if [ "$LOCK_MOVED" = 0 ]; then dec=pass; reason="lock unchanged (${NLOCK:0:8})"
    else
        read -r dec reason < <(gate_decision)
        # only enforce waits (log decides at once); the time spent here comes out of the farm wait's budget (GATE_WAITED)
        if [ "$LOCK_GATE" = enforce ] && [ "$dec" = hold ] && [ "${reason#the rollout record describes lock }" != "$reason" ] && [ "$FARM_WAIT_MAX" -gt 0 ]; then
            log "gate: waiting up to ${FARM_WAIT_MAX}s for the farm to publish the record for lock ${NLOCK:0:8}"
            while [ "$gw" -lt "$FARM_WAIT_MAX" ]; do
                sleep 30; gw=$((gw + 30))
                read -r dec reason < <(gate_decision)
                [ "$dec" = hold ] && [ "${reason#the rollout record describes lock }" != "$reason" ] || break
            done
            reason+=" (index polled ${gw}s)"
        fi
        # --accept-lock: one node, one lock, a forced run only; a prefix of at least 8 hex digits of main's lock blob. It acts
        # only under enforce; log mode holds nothing, so it only says it would be accepted.
        if [ "$dec" = hold ] && [ -n "$ACCEPT_LOCK" ]; then
            if [ "$FORCE" = 1 ] && [[ "$ACCEPT_LOCK" =~ ^[0-9a-f]{8,40}$ ]] && [ "${NLOCK#"$ACCEPT_LOCK"}" != "$NLOCK" ]; then
                if [ "$LOCK_GATE" = enforce ]; then acc=$reason; dec=pass; reason="accepted by $BY with --accept-lock (the gate held: $acc)"
                else reason+="; would be accepted by --accept-lock"; fi
            else reason+="; --accept-lock $ACCEPT_LOCK does not name main's lock ${NLOCK:0:12} — not accepted"; fi
        fi
    fi
    GATE_WAITED=$gw
    if [ "$LOCK_GATE" = enforce ]; then log "lock gate (enforce): $dec — $reason"; else log "lock gate ($LOCK_GATE): would $dec — $reason"; fi
    local held=0; [ "$LOCK_GATE" = enforce ] && [ "$dec" = hold ] && held=1
    [ -d "$TEXTFILE_DIR" ] && { echo "# HELP nixos_autodeploy_lock_gate_would_hold 1 when the lock gate would hold this run (log mode: nothing is held)"
        echo "# TYPE nixos_autodeploy_lock_gate_would_hold gauge"; echo "nixos_autodeploy_lock_gate_would_hold $([ "$dec" = hold ] && echo 1 || echo 0)"
        echo "# HELP nixos_autodeploy_lock_gate_held 1 when the enforcing lock gate held this run (no deploy)"; echo "# TYPE nixos_autodeploy_lock_gate_held gauge"
        echo "nixos_autodeploy_lock_gate_held $held"
        echo "# HELP nixos_autodeploy_lock_gate_timestamp Unix time of the last gate evaluation"; echo "# TYPE nixos_autodeploy_lock_gate_timestamp gauge"
        echo "nixos_autodeploy_lock_gate_timestamp $(date +%s)"; } > "$TEXTFILE_DIR/autodeploy_gate.prom.tmp" && mv "$TEXTFILE_DIR/autodeploy_gate.prom.tmp" "$TEXTFILE_DIR/autodeploy_gate.prom"
    if [ -n "$acc" ]; then
        [ "$MODE" = dry-run ] || tg "<b>autoSystemDeploy $PROFILE</b>: lock ${NLOCK:0:8} ACCEPTED by $BY (--accept-lock) — the gate held: $acc"
        # the hold of a revert record (gate_decision): this node leaves the reverted lock for main's
        [ "${acc#main reverted lock }" = "$acc" ] || INFO+=("lock downgrade: main's lock was reverted to ${NLOCK:0:8}")
    fi
    [ "$held" = 1 ] || return 0
    # Held: exit before the checkout is touched; never proceeds on a timeout (plan decision 3). One Telegram line per (node,
    # lock) behind $STATE/gate-held ("lock first-held alerted"); a forced run is a human waiting: always told, with the override.
    local now s_lock s_first s_sent; now=$(date +%s)
    read -r s_lock s_first s_sent 2>/dev/null < "$STATE/gate-held" || s_lock=""
    if [ "$s_lock" != "$NLOCK" ] || ! [[ "${s_first:-}" =~ ^[0-9]+$ ]]; then s_first=$now; s_sent=0; fi
    if [ "$MODE" = dry-run ]; then :   # a dry run never sends Telegram and never counts as the line for this lock
    elif [ "$FORCE" = 1 ]; then
        tg "<b>deploy-now $PROFILE</b>: HELD by the lock gate — $reason. Override for this node and lock: sudo dotfiles-deploy-now --accept-lock ${NLOCK:0:12}"
    elif [ "$s_sent" != 1 ] && [ $((now - s_first)) -ge $((GATE_QUIET_DAYS * 86400)) ]; then
        tg "<b>autoSystemDeploy $PROFILE</b>: lock ${NLOCK:0:8} held by the gate$([ "$GATE_QUIET_DAYS" -gt 0 ] && echo " for $(( (now - s_first) / 86400 )) d") — $reason. It waits; one line per lock."
        s_sent=1
    fi
    [ "$MODE" = dry-run ] || echo "$NLOCK $s_first $s_sent" > "$STATE/gate-held"
    metrics 2; exit 75
}
# Ring phase of this node for main's lock (plan §3.1/§3.3): only a deploy that changed the lock writes one, through the
# writer install.sh shares (scripts/lock-phase.py: forward-only per lock, lock-status.json + autodeploy_lock.prom).
# blocked is lifted to deployed only by a later deploy of the same lock that activates it and still counts as a lock
# change (autoSystemDeploy, or install.sh without -b); `install.sh -b` + reboot reports nothing.
LOCK_PHASE_PY=${AUTODEPLOY_LOCK_PHASE_PY:-$(dirname "$(readlink -f "$0")")/lock-phase.py}
lock_phase() {
    [ "$LOCK_MOVED" = 1 ] || return 0
    log "$(python3 "$LOCK_PHASE_PY" "$STATE/lock-status.json" "$TEXTFILE_DIR" "$PROFILE" "$NLOCK" "$1" "$HEAD" "${PRE_FAILED_UNITS:-}" "${PRE_FAILED_USER:-}" "${PRE_UP:-}" 2>&1 || echo "lock phase $1 NOT written")"
}
# One deploy per checkout, shared with install.sh (same pid file; see install.sh deploy_lock_take)
LOCK="$SCRIPT_DIR/.git/deploy.lock"; LOCKED=0
# The exit code also goes to a file for dotfiles-deploy-now: systemd resets ExecMainStatus to 0 once a oneshot
# goes inactive (measured on VPS 2026-10-25: a 75 skip read back as 0).
# This run's flake evals (the secret-files getFlake, the build, the switch, the home-manager builds) copy the
# checkout into the store: deleted on the way out. Only where nixStoreSourceSweepEnable is on (it sets keep-derivations=false; elsewhere
# the .drv files pin every copy). A path still alive (the farm's build of the same tree holds a temp root on it: same
# content = same path) is left to the farm's retried delete.
STORE_DIR=${AUTODEPLOY_STORE_DIR:-/nix/store}; DROP_SOURCES=${AUTODEPLOY_DROP_SOURCES:-0}; EVALUATED=0
drop_sources() {
    local s
    for s in "$STORE_DIR"/*-source; do
        [ -f "$s/secrets/domains.nix" ] || continue
        nix --extra-experimental-features nix-command store delete "$s" >/dev/null 2>&1 || log "decrypted source copy still alive: $s (the farm's delete retries)"
    done
}
on_exit() { local rc=$?; [ "$EVALUATED" = 1 ] && [ "$DROP_SOURCES" = 1 ] && drop_sources; [ "$LOCKED" = 1 ] && as_owner rm -f "$LOCK"; [ -n "${AUTODEPLOY_RC_FILE:-}" ] && echo "$rc" > "$AUTODEPLOY_RC_FILE"; }
trap on_exit EXIT
# as the owner: with noclobber bash still opens, and writes, a link to a device
take_lock() {
    local holder pid i
    for i in 1 2; do
        if as_owner sh -c 'set -C; echo "$1" > "$2"' _ "$$ autoSystemDeploy $(date +%s)" "$LOCK" 2>/dev/null; then LOCKED=1; return 0; fi
        holder=$(owner_cat "$LOCK"); pid=${holder%% *}
        [[ "$holder" =~ ^[0-9]+( [A-Za-z0-9._-]+)*$ ]] || pid=""
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then log "another deploy is running on this checkout (${holder% *}) — skipped"; tgq "<b>autoSystemDeploy $PROFILE</b>: skipped, another deploy is running (${holder% *})"; metrics 2; exit 75; fi
        as_owner rm -f "$LOCK"
    done
    log "cannot take $LOCK"; metrics 0; exit 1
}

PRE_GEN=""; PRE_SYS=""; GATE_WAITED=0
log "autoSystemDeploy $PROFILE in $SCRIPT_DIR (owner $OWNER, flags '$INSTALL_FLAGS', mode '${MODE:-real}', via $VIA by $BY$([ "$REDEPLOY" = 1 ] && echo ', redeploy')$([ "$REQUIRE_FARM" != 1 ] && echo ', no farm'))"
if [ -f "$STATE/cooldown" ]; then
    [ "$FORCE" = 1 ] || skip "cooldown stamp present since $(stat -c %y "$STATE/cooldown" | cut -c1-16) — a human must check the last rollback and rm $STATE/cooldown"
    log "cooldown stamp present since $(stat -c %y "$STATE/cooldown" | cut -c1-16) — forced run goes ahead; the stamp is removed only if this deploy is green"
fi
take_lock
[ -s "$KEY" ] || { log "no deploy key at $KEY (dotfiles-deploy-keygen.service)"; tg "<b>autoSystemDeploy $PROFILE</b>: no deploy key"; metrics 0; exit 1; }
"$GIT" config --global --add safe.directory "$SCRIPT_DIR" >/dev/null 2>&1 || true

# 1. the checkout must be ours to reset: no local commits, nothing modified except the hardware config
# untracked files (??) survive a reset --hard untouched; only modified/staged tracked files are a reason to stop
dirty=$(as_owner "$GIT" -C "$SCRIPT_DIR" status --porcelain 2>/dev/null | grep -vE '^\?\? | system/hardware-configuration.nix$' || true)
if [ -n "$dirty" ]; then log "local changes present — not touching this checkout:"; echo "$dirty" | head -5; tgq "<b>autoSystemDeploy $PROFILE</b>: skipped, local changes in the checkout"; metrics 2; exit 75; fi
# fetch the manifest's origin URL, not the checkout's `origin`: a node whose remotes install.sh has not realigned yet
# (DESK_A 2026-10-24: origin was still https GitHub, private since 10-23) would otherwise never update itself
ORIGIN_URL=$(owner_cat "$SCRIPT_DIR/.dotfiles-remotes" | sed -n 's/^origin=//p'); [ -n "$ORIGIN_URL" ] || ORIGIN_URL=origin
# Resume race (measured on LAPTOP_YOGA 2026-10-28..11-08, 10/10 script runs): auto-deploy-resume-kick starts this unit
# in the same second as "PM: suspend exit", wifi associates 4-6 s later, so every fetch died on "Could not resolve
# hostname gitea.local.akunito.com". The 3 h OnUnitInactiveSec counts awake time only (sessions of 10-30 min): it fired
# 5 times in 10 days, all at a resume on battery (ConditionACPower skip). 11 days without an automatic deploy, silent (tgq).
# Wait for origin's TCP port before fetching, bounded by wall time (getent alone can take 10 s with a silent nameserver).
# Name not resolvable but tailnet up (off home: only the home router answers for *.local.akunito.com, tailscale
# accept-dns is off on the laptops) → fetch by ORIGIN_IP; /etc/ssh/ssh_known_hosts lists [100.64.0.6]:2223 (gitea-client.nix).
ORIGIN_IP=${AUTODEPLOY_ORIGIN_IP:-$FARM_IP}
tcp_open() { timeout 3 "$BASH" -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$1" "$2" 2>/dev/null; }
# Same rule as ConditionACPower=true: an AC supply online, or no AC supply known at all.
on_ac() { local d t seen=0; for d in /sys/class/power_supply/*; do t=$(cat "$d/type" 2>/dev/null) || continue; [ "$t" = Battery ] && continue; seen=1; [ "$(cat "$d/online" 2>/dev/null)" = 1 ] && return 0; done; [ "$seen" = 0 ]; }
# SECONDS is wall time: a laptop suspended mid-wait resumed with the budget long spent and gave up on the first probe,
# before Wi-Fi/tailnet were back (YOGA 2026-11-16 20:03 → resumed 11-21 11:43: "unreachable after 402043s"; its resume
# kick was absorbed by that stale run). One loop is ≤ ~13 s, so a gap > 60 s between checks = it slept → new budget.
# ConditionACPower is only checked when the unit starts, so a run that wakes on battery skips here instead of switching.
# Uses wait_origin's locals t0/prev (bash dynamic scope).
awake() {
    local gap=$((SECONDS - prev)); prev=$SECONDS
    [ "$gap" -gt 60 ] || return 0
    [ "$LAPTOP" = 1 ] && [ "$FORCE" != 1 ] && ! on_ac && skip "laptop: resumed on battery after ${gap}s asleep mid-run"
    log "resumed after ${gap}s asleep — waiting for origin again"; t0=$SECONDS
}
wait_origin() {
    local host port t0=$SECONDS prev=$SECONDS max=${AUTODEPLOY_NET_WAIT:-$([ "$LAPTOP" = 1 ] && echo 180 || echo 60)}
    FETCH_URL=$ORIGIN_URL
    read -r host port < <(printf '%s\n' "$ORIGIN_URL" | sed -nE 's#^ssh://([^@/]+@)?([^:/]+)(:([0-9]+))?/.*#\2 \4#p')
    [ -n "${host:-}" ] || return 0 # not an ssh:// URL (remote name fallback): let git report
    port=${port:-22}
    while :; do
        awake
        if timeout 5 getent hosts "$host" >/dev/null; then
            tcp_open "$host" "$port" && break
        elif [ -n "$ORIGIN_IP" ] && tcp_open "$ORIGIN_IP" "$port"; then
            FETCH_URL=${ORIGIN_URL/"$host"/"$ORIGIN_IP"}; log "origin $host does not resolve here — fetching by IP $ORIGIN_IP"; break
        fi
        awake
        [ $((SECONDS - t0)) -ge "$max" ] && { log "origin $host:$port unreachable after $((SECONDS - t0))s"; return 1; }
        sleep 5
    done
    awake
    [ $((SECONDS - t0)) -lt 2 ] || log "origin reachable after $((SECONDS - t0))s"
}
# Laptops only run while on AC, often off-tailnet: a failed fetch stays quiet (tgq) until the last good one is > 3 d old,
# then Telegram once a day. infra-notify posts to the relay on 100.64.0.6 by IP: the alert arrives whenever the tailnet
# is up (DNS or Gitea broken), not when the laptop never reaches the tailnet (the VPS does not scrape laptop metrics).
fetch_failed() {
    local now last; now=$(date +%s)
    [ -s "$STATE/last-fetch-ok" ] || echo "$now" > "$STATE/last-fetch-ok"
    last=$(cat "$STATE/last-fetch-ok"); [[ "$last" =~ ^[0-9]+$ ]] || last=$now
    log "fetch origin failed (last good fetch $(( (now - last) / 3600 )) h ago)"
    tgq "<b>autoSystemDeploy $PROFILE</b>: origin (Gitea) unreachable — skipped"
    if [ "$LAPTOP" = 1 ] && [ $((now - last)) -gt 259200 ] && [ $((now - $(stat -c %Y "$STATE/fetch-alert" 2>/dev/null || echo 0))) -gt 86400 ]; then
        tg "<b>autoSystemDeploy $PROFILE</b>: no successful fetch of origin for $(( (now - last) / 86400 )) d — this laptop is not updating (log: $LOG)"
        touch "$STATE/fetch-alert"
    fi
    metrics 2; exit 75
}
fetched=0
if wait_origin; then
    for i in 1 2 3; do
        gitk fetch -q "$FETCH_URL" "+refs/heads/main:refs/remotes/origin/main" && { fetched=1; break; }
        [ "$i" = 3 ] || sleep 15
    done
fi
[ "$fetched" = 1 ] || fetch_failed
date +%s > "$STATE/last-fetch-ok"; rm -f "$STATE/fetch-alert"
ahead=$(as_owner "$GIT" -C "$SCRIPT_DIR" rev-list --count origin/main..HEAD 2>/dev/null || echo 0)
if [ "$ahead" != 0 ]; then log "$ahead local commit(s) not on origin/main — not touching this checkout"; tgq "<b>autoSystemDeploy $PROFILE</b>: skipped, $ahead unpushed local commit(s)"; metrics 2; exit 75; fi
read -r deployed dlock dts < <(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(d.get("rev") or "-",d.get("lock_sha") or "-",d.get("ts") or 0)' <(owner_cat "$LOG_DIR/last-deploy.json") 2>/dev/null || echo "- - 0")
# the user's file, and bash runs what is in an arithmetic expression: "a[$(cmd)]"
[[ "$dts" =~ ^[0-9]+(\.[0-9]+)?$ ]] || dts=0
NEW=$(as_owner "$GIT" -C "$SCRIPT_DIR" rev-parse origin/main)
reset_main() { as_owner "$GIT" -C "$SCRIPT_DIR" reset -q --hard origin/main || { log "reset to origin/main FAILED"; tg "<b>autoSystemDeploy $PROFILE</b>: git reset to ${NEW:0:8} failed (log: $LOG)"; metrics 0; exit 1; }; }
[ "$NEW" = "$deployed" ] && [ "$REDEPLOY" != 1 ] && { reset_main; skip "already deployed ${NEW:0:8} (dotfiles-deploy-now --redeploy to rebuild it)"; }
# Lock gate (AINF-637 plan §3.3), before the laptop rules (laptop mode deploys a moved lock at any retry) and before the
# checkout is touched. "log" evaluates and logs the decision only; "enforce" holds (exit 75) unless --accept-lock names the lock.
NLOCK=$(as_owner "$GIT" -C "$SCRIPT_DIR" rev-parse origin/main:flake.lock)
LOCK_MOVED=0; [ "$NLOCK" != "$dlock" ] && LOCK_MOVED=1
[ "$LOCK_GATE" = off ] || lock_gate
if [ "$LAPTOP" = 1 ] && [ "$FORCE" != 1 ]; then
    age=$(( ($(date +%s) - ${dts%.*}) / 86400 ))
    # checked BEFORE the reset: a skipped laptop keeps the checkout the human left there
    [ "$LOCK_MOVED" = 0 ] && [ "$age" -lt "$MIN_AGE_DAYS" ] && skip "laptop: flake.lock unchanged and last deploy ${age} d ago (< $MIN_AGE_DAYS d)"
    # a switch that failed at this rev fails again: no Telegram + new generation every 3 h until main moves
    # expires after 24 h: a laptop's build failure is mostly network/disk/suspend, not the rev
    read -r frev fts freason 2>/dev/null < "$STATE/switch-failed" || frev=""
    [[ "${fts:-}" =~ ^[0-9]+$ ]] || fts=0
    [ "$frev" = "$NEW" ] && [ $(( $(date +%s) - fts )) -lt 86400 ] && skip "laptop: the switch of ${NEW:0:8} failed $(( ($(date +%s) - fts) / 60 )) min ago (${freason:-?}) — retried after 24 h, a new commit or dotfiles-deploy-now"
fi
reset_main
HEAD=$(as_owner "$GIT" -C "$SCRIPT_DIR" rev-parse HEAD)
[ "$HEAD" = "$NEW" ] || { log "HEAD ${HEAD:0:8} != origin/main ${NEW:0:8} after reset"; metrics 0; exit 1; }
log "candidate: ${HEAD:0:8} (deployed: ${deployed:0:8})"

# 2. the farm must have built this rev for this profile (then every path is a download)
farm_state() { farm_index | python3 -c 'import json,sys;d=json.load(sys.stdin);p=d.get("profiles",{}).get(sys.argv[1],{});print(p.get("status",""),p.get("rev",""))' "$FARM_PROFILE" 2>/dev/null || echo "unreachable"; }
waited=$GATE_WAITED   # the gate may already have spent part of FARM_WAIT_MAX waiting for the farm
while :; do
    read -r fstatus frev < <(farm_state)
    if [ "$fstatus" = ok ] && [ "$frev" = "$HEAD" ]; then log "farm: ${HEAD:0:8} built ok"; break; fi
    if [ "$REQUIRE_FARM" != 1 ]; then log "farm: $fstatus ${frev:0:8} — proceeding without it (REQUIRE_FARM=0)"; break; fi
    if [ "$fstatus" = failed ] && [ "$frev" = "$HEAD" ]; then tg "<b>autoSystemDeploy $PROFILE</b>: farm build of ${HEAD:0:8} FAILED — not deploying"; metrics 2; exit 75; fi
    [ "$waited" -ge "$FARM_WAIT_MAX" ] && { tg "<b>autoSystemDeploy $PROFILE</b>: farm has not built ${HEAD:0:8} after $((waited/60)) min ($fstatus ${frev:0:8}) — not deploying"; metrics 2; exit 75; }
    sleep 30; waited=$((waited+30))
done
[ "$MODE" = dry-run ] && { log "dry-run: would deploy ${HEAD:0:8} now"; metrics 2; exit 0; }

# 3. hardware-config regen with the autoSystemUpdate guards (strip autofs/nfs/overlay, profile anchors)
HW="$SCRIPT_DIR/system/hardware-configuration.nix"; HWN="$STATE/hardware-configuration.nix.new"
if nixos-generate-config --show-hardware-config > "$HWN" 2>/dev/null && [ -s "$HWN" ]; then
    python3 - "$HWN" <<'PY'
import re,sys
p=sys.argv[1]; c=open(p).read()
c=re.sub(r'\n  fileSystems\."[^"]+" =\n    \{ device = "[^"]*";\n      fsType = "(?:autofs|nfs4?|overlay)";\n    \};\n','\n',c)
c=re.sub(r'\n  fileSystems\."[^"]*/docker/[^"]*" =\n    \{[^}]*\};\n','\n',c)
open(p,'w').write(c)
PY
    bad=0; grep -qE 'fsType = "overlay"' "$HWN" && bad=1; grep -q 'fileSystems\."[^"]*/docker/' "$HWN" && bad=1
    req=""; case "$PROFILE" in NAS_PROD) req="nvme cryptroot ssdpool extpool" ;; VPS_PROD) req="cryptroot" ;; esac
    for m in $req; do grep -q "$m" "$HWN" || bad=1; done; grep -q 'fileSystems."/"' "$HWN" || bad=1
    if [ "$bad" != 0 ]; then log "hardware-config regen rejected — keeping the existing file"
    elif as_owner sh -c 'rm -f "$1.new"; cat > "$1.new" && mv "$1.new" "$1"' _ "$HW" < "$HWN"; then log "hardware-config regenerated and validated"
    else log "hardware-config could not be written — keeping the existing file"; fi
    rm -f "$HWN"
else rm -f "$HWN"; log "nixos-generate-config produced nothing — keeping the existing file"; fi

# Same cache preflight as install.sh, before the first nix call (the secret-files eval fetches inputs after a lock bump):
# without it nix retried each dead private cache 5×5 s per invocation (LAPTOP_YOGA 2026-11-08, DESK and DESK_W11 off:
# ~1 min of the 3 min deploy). Exported, so home-manager (runuser keeps the environment) gets it too.
NIX_CONFIG_PREFLIGHT=$(sh "$LIB/warm-binary-caches.sh")
[ -n "$NIX_CONFIG_PREFLIGHT" ] && export NIX_CONFIG="${NIX_CONFIG:+$NIX_CONFIG
}$NIX_CONFIG_PREFLIGHT"
# 4. render secret files like install.sh does, then switch
# secrets/ modes like install.sh's harden_secret_permissions (git-crypt unlock writes 0644 plaintext)
if [ -d "$SCRIPT_DIR/secrets" ]; then as_owner chmod 0700 "$SCRIPT_DIR/secrets" 2>/dev/null; as_owner find "$SCRIPT_DIR/secrets" -type f \( -name '*.nix' -o -name '*.txt' \) ! -name '*.template' -exec chmod 0600 {} + 2>/dev/null; fi
if [ -f "$LIB/render-secret-files.py" ]; then
    EVALUATED=1
    nix --extra-experimental-features 'nix-command flakes' eval --json --impure --expr "(builtins.getFlake \"git+file://$SCRIPT_DIR\").nixosConfigurations.\"$PROFILE\".config.homelab.secretFiles or { }" 2>/dev/null | python3 "$LIB/render-secret-files.py" || log "secret files render failed (continuing)"
fi
# No switch under a running database dump (VPS: hourly at :00, so the Friday deploy runs at :20; a switch that
# restarts postgresql/mysql mid-dump fails the dump). Bounded: after BACKUP_WAIT_MAX the switch goes ahead anyway.
BACKUP_UNITS=('postgresql-backup*.service' 'mariadb-backup*.service' 'database-backup*.service' 'redis-pre-backup-bgsave.service')
wait_backups() {
    local b w=0 max=${AUTODEPLOY_BACKUP_WAIT_MAX:-1200}
    while b=$(busy_units "${BACKUP_UNITS[@]}"); [ -n "$b" ]; do
        [ "$w" -ge "$max" ] && { log "database backup still running after $((w / 60)) min (${b% }) — switching anyway"; return 0; }
        [ "$w" = 0 ] && log "database backup running (${b% }) — waiting before the switch"
        sleep 15; w=$((w + 15))
    done
    [ "$w" = 0 ] || log "database backup done after ${w}s"
}
# Watched stateful packages (plan §6). nix store diff-closures prints "name: old → new, size": the size ANSI-coloured even
# into a pipe, ∅ = absent, several versions comma-separated ("docker-compose: 5.4.0, 5.6.0 → 5.6.1, 5.8.0, -12.9 MiB"),
# measured on VPS gens 496 → 533 (2026-12-03). Sets STATEFUL ("gitea 1.27.3 → 28.4.0; linux …") and STATEFUL_PKGS
# ("name:newversion" tokens). postgresql-and-plugins and moby repeat postgresql and docker: not watched.
# diff-closures prints per name the versions REMOVED → ADDED, not old → new: a version present in both closures is left
# out, so ∅ also means "nothing removed". VPS gens 546 → 547 (2026-12-12): "docker: ∅ → 29.10.1" although system-path
# had docker-29.9.3, because a second docker-29.9.3 (secnews-root-images) stayed in the new closure (AINF-702). On a
# watched ∅ both closures are listed (nix path-info -r, ~0.16 s on the VPS) and, when the name is in both, the note gives
# the full version sets ("docker 29.9.3 → 29.9.3, 29.10.1"); absent from one side or a failed listing keeps the ∅.
# Grouping copied from diff-closures.cc + names.cc (nix 2.34): output suffix "-[a-z]+|lib32|lib64" stripped, then
# name/version split at the first "-" not followed by a letter; an empty version prints as ε.
STATEFUL=""; STATEFUL_PKGS=""; SNAP_DIR=""
SNAP_ROOT=${AUTODEPLOY_SNAPSHOT_DIR:-/var/backups/pre-deploy}
SNAP_TIMEOUT=${AUTODEPLOY_SNAPSHOT_TIMEOUT:-600}   # per dump; a dump that hangs is a note, never a stalled deploy
STATEFUL_PY='
import re,subprocess,sys
W=("postgresql","mariadb-server","redis","gitea","grafana","headscale","vaultwarden","prometheus","zfs-kernel","zfs-user","docker","linux")
ansi=re.compile(r"\x1b\[[0-9;]*m"); size=re.compile(r"^[+-]?[0-9.]+ [KMGT]?i?B$")
outp=re.compile(r"(.*)-([a-z]+|lib32|lib64)"); hashp=re.compile(r"^/nix/store/[0-9a-z]{32}-"); num=re.compile(r"(\d+)")
cache={}
def closure(p):
    if p not in cache:
        g={}
        try:
            r=subprocess.run(["nix","--extra-experimental-features","nix-command","path-info","-r",p],stdin=subprocess.DEVNULL,capture_output=True,text=True,timeout=60)
            if r.returncode==0:
                for s in r.stdout.split():
                    b=hashp.sub("",s); m=outp.fullmatch(b)
                    if m: b=m.group(1)
                    n,v=b,""
                    for i in range(len(b)-1):
                        if b[i]=="-" and not b[i+1].isalpha(): n,v=b[:i],b[i+1:]; break
                    g.setdefault(n,set()).add(v or "ε")
        except Exception: g={}
        cache[p]=g
    return cache[p]
def vkey(v): return [int(x) if i%2 else x for i,x in enumerate(num.split(v))]
def full(p,n): return ", ".join(sorted(closure(p).get(n,()),key=vkey)) if p else ""
note=[]; toks=[]
for l in sys.stdin:
    n,sep,b=ansi.sub("",l).strip().partition(": ")
    if not sep or n not in W or " → " not in b: continue
    old,_,new=b.partition(" → ")
    new=", ".join(v for v in new.split(", ") if not size.match(v))
    if "∅" in (old,new):
        o=full(sys.argv[1] if len(sys.argv)>2 else "",n); w=full(sys.argv[2] if len(sys.argv)>2 else "",n)
        if o and w and o!=w: old,new=o,w
    note.append("%s %s → %s" % (n,old,new)); toks.append("%s:%s" % (n,new.replace(", ",",").replace(" ","_")))
print("; ".join(note)); print(" ".join(toks))
'
stateful_diff() {
    local out
    out=$(nix --extra-experimental-features nix-command store diff-closures "$PRE_SYS" "$BUILT" 2>/dev/null | python3 -c "$STATEFUL_PY" "$PRE_SYS" "$BUILT" 2>/dev/null) || return 0
    { read -r STATEFUL; read -r STATEFUL_PKGS; } <<<"$out"
    [ -z "$STATEFUL" ] || { log "stateful: $STATEFUL"; INFO+=("stateful: $STATEFUL"); }
}
# Snapshot of the services whose data a rollback cannot take back (AUTODEPLOY_SNAPSHOT_PG="svc:db …", _SQLITE="svc:/path …",
# from auto-deploy.nix), only those whose version moves; newest 3 sets kept. A missing tool or a failed dump is a warn
# note, never a reason not to deploy.
snapshot_stateful() {
    local spec svc db want="" own tmp rc
    for spec in ${AUTODEPLOY_SNAPSHOT_PG:-} ${AUTODEPLOY_SNAPSHOT_SQLITE:-}; do svc=${spec%%:*}; [[ " $STATEFUL_PKGS " == *" $svc:"* ]] && want+=" $spec "; done
    [ -n "$want" ] || return 0
    if ! { install -d -m 0711 "$SNAP_ROOT" && SNAP_DIR=$SNAP_ROOT/$(date +%Y%m%d-%H%M%S) && install -d -m 0700 "$SNAP_DIR"; }; then
        NOTES+=("pre-deploy snapshot skipped: cannot create a set in $SNAP_ROOT"); SNAP_DIR=""; return 0
    fi
    for spec in ${AUTODEPLOY_SNAPSHOT_PG:-}; do
        [[ "$want" == *" $spec "* ]] || continue
        svc=${spec%%:*}; db=${spec#*:}
        command -v pg_dump >/dev/null || { NOTES+=("snapshot of $svc skipped: no pg_dump"); continue; }
        if timeout "$SNAP_TIMEOUT" "$(ru_path)" -u postgres -- pg_dump -Fc "$db" > "$SNAP_DIR/$svc.pgdump"; then log "snapshot: $svc (pg_dump $db) → $SNAP_DIR"
        else rc=$?; rm -f "$SNAP_DIR/$svc.pgdump"; NOTES+=("snapshot of $svc (pg_dump $db) $([ "$rc" = 124 ] && echo "timed out after ${SNAP_TIMEOUT}s" || echo failed)"); fi
    done
    for spec in ${AUTODEPLOY_SNAPSHOT_SQLITE:-}; do
        [[ "$want" == *" $spec "* ]] || continue
        svc=${spec%%:*}; db=${spec#*:}
        command -v sqlite3 >/dev/null || { NOTES+=("snapshot of $svc skipped: no sqlite3"); continue; }
        [ -f "$db" ] || { NOTES+=("snapshot of $svc skipped: no $db"); continue; }
        # as the file's owner: a root sqlite3 on a WAL database may create root-owned -wal/-shm files the service cannot open
        own=$(stat -c %U "$db"); tmp=$(mktemp -d "$SNAP_ROOT/.tmp.XXXXXX") || tmp=""
        # .timeout: wait up to 5 s for a writer's lock instead of failing at once
        rc=1; [ -n "$tmp" ] && chown "$own" "$tmp" && { timeout "$SNAP_TIMEOUT" "$(ru_path)" -u "$own" -- sqlite3 -cmd '.timeout 5000' "$db" ".backup '$tmp/$svc.sqlite3'"; rc=$?; }
        if [ "$rc" = 0 ] && mv "$tmp/$svc.sqlite3" "$SNAP_DIR/"; then
            chown 0:0 "$SNAP_DIR/$svc.sqlite3" 2>/dev/null; log "snapshot: $svc (sqlite3 $db) → $SNAP_DIR"
        else NOTES+=("snapshot of $svc (sqlite3 $db) $([ "$rc" = 124 ] && echo "timed out after ${SNAP_TIMEOUT}s" || echo failed)"); fi
        [ -z "$tmp" ] || rm -rf "$tmp"
    done
    find "$SNAP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '20*' | sort | head -n -3 | xargs -r rm -rf
}
# PostgreSQL's own log (logging_collector on: it is not in the journal): file sizes before the switch, read from there after.
PGLOG_DIR=""; PGLOG_SIZES=""
pg_log_mark() {
    systemctl is-active --quiet postgresql || return 0
    local r on dd ld
    r=$(timeout 20 "$(ru_path)" -u postgres -- psql -XAtc "select current_setting('logging_collector'), current_setting('data_directory'), current_setting('log_directory')" 2>/dev/null) || return 0
    IFS='|' read -r on dd ld <<<"$r"; [ "$on" = on ] || return 0
    case "$ld" in /*) PGLOG_DIR=$ld ;; *) PGLOG_DIR=$dd/$ld ;; esac
    PGLOG_SIZES=$(find "$PGLOG_DIR" -maxdepth 1 -type f -printf '%s %p\n' 2>/dev/null)
}
# Warn-once notes after the switch (plan §6), each once per value through a stamp in $STATE/warn-once.
WARN_DIR=$STATE/warn-once
STATEFUL_RE='migrat|schema|collation|upgrade|incompatible'
# printed at every start, not a migration: gitea's runMigrate() path banner, grafana's feature-toggle list (VPS journal 2026-12-03);
# "collation version mismatch" is the pg-collation note's (vaultwarden's journal held 386 of them, phase-4 audit)
STATEFUL_BENIGN='runMigrate\(\) \[I\] (AppPath|AppWorkPath|Custom path|Log path|Configuration file):|msg=FeatureToggles|collation version mismatch'
declare -A STATEFUL_UNIT=([postgresql]=postgresql.service [mariadb-server]=mysql.service [redis]='redis-*.service' [gitea]=gitea.service
    [grafana]=grafana.service [headscale]=headscale.service [vaultwarden]=vaultwarden.service [prometheus]=prometheus.service)
warn_once() { # $1 key $2 value $3 note (empty = record the value only)
    [ "$(cat "$WARN_DIR/$1" 2>/dev/null)" = "$2" ] && return 0
    mkdir -p "$WARN_DIR" && printf '%s\n' "$2" > "$WARN_DIR/$1"
    [ -z "$3" ] || NOTES+=("$3")
}
first_of() { local l; l=$(printf '%s\n' "$1" | grep -iE -m1 'error|fail|incompatible|warn' || printf '%s\n' "$1" | head -1); printf '%s' "${l:0:160}"; }
stateful_notes() {
    local d t pkg ver u lines n f off msgs new
    if systemctl is-active --quiet postgresql; then
        # datcollversion NULL = nothing recorded (template0 on the VPS, 2026-12-03): not drift
        d=$(timeout 30 "$(ru_path)" -u postgres -- psql -XAtc "select string_agg(datname||' '||datcollversion||' → '||coalesce(pg_database_collation_actual_version(oid),'?'), ', ' order by datname) from pg_database where datcollversion is not null and datcollversion is distinct from pg_database_collation_actual_version(oid)" 2>/dev/null)
        if [ -n "$d" ]; then warn_once pg-collation "$d" "postgresql collation drift: $d (REINDEX, then ALTER DATABASE … REFRESH COLLATION VERSION)"; else rm -f "$WARN_DIR/pg-collation"; fi
    fi
    # exit 0 = an upgrade is needed, 1 = not (measured on the VPS 2026-12-03: 11.4.13 over tables of 11.4.8 → 1, "both 11.4")
    if systemctl is-active --quiet mysql && command -v mariadb-upgrade >/dev/null && timeout 60 mariadb-upgrade --check-if-upgrade-is-needed >/dev/null 2>&1; then
        warn_once mariadb-upgrade "$(timeout 10 mariadb -Nse 'select version()' 2>/dev/null)" "mariadb system tables are behind the server version: run mariadb-upgrade"
    fi
    # the watched units whose version moved: their journal since the switch, once per version (no priority filter: these log at info)
    for t in $STATEFUL_PKGS; do
        pkg=${t%%:*}; ver=${t#*:}; u=${STATEFUL_UNIT[$pkg]:-}; [ -n "$u" ] || continue
        [ "$(cat "$WARN_DIR/journal-$pkg" 2>/dev/null)" = "$ver" ] && continue
        lines=$(journalctl -u "$u" --since "@$SWITCH_T0" -o cat --no-pager 2>/dev/null | grep -iE "$STATEFUL_RE" | grep -vE "$STATEFUL_BENIGN")
        n=0; [ -z "$lines" ] || n=$(printf '%s\n' "$lines" | wc -l)
        warn_once "journal-$pkg" "$ver" "$([ "$n" = 0 ] || echo "$pkg $ver: $n journal line(s) about migrations since the switch, e.g. $(first_of "$lines")")"
    done
    # PostgreSQL's log files from the pre-switch sizes on; each message (pid prefix dropped, digits → #) is reported once.
    # Needed: the VPS log repeats the collation warning of two retired databases ~950 times a day (2026-12-03).
    [ -n "$PGLOG_DIR" ] || return 0
    lines=""
    while IFS= read -r f; do
        off=$(printf '%s\n' "$PGLOG_SIZES" | awk -v f="$f" '{s = $1; sub(/^[0-9]+ /, "")} $0 == f {print s}')
        lines+=$(tail -c +$(( ${off:-0} + 1 )) "$f" 2>/dev/null | grep -iE "$STATEFUL_RE")$'\n'
    done < <(find "$PGLOG_DIR" -maxdepth 1 -type f -newermt "@$SWITCH_T0" 2>/dev/null)
    msgs=$(printf '%s' "$lines" | sed -E 's/^\[[0-9]+\] //; s/[0-9]+/#/g' | grep -v '^$' | sort -u)
    [ -n "$msgs" ] || return 0
    new=$(comm -23 <(printf '%s\n' "$msgs") <(sort -u "$WARN_DIR/pglog" 2>/dev/null))
    [ -n "$new" ] || return 0
    mkdir -p "$WARN_DIR" && printf '%s\n' "$new" >> "$WARN_DIR/pglog"
    NOTES+=("postgresql log: $(printf '%s\n' "$new" | wc -l) new message(s) about migrations/collation since the switch, e.g. $(first_of "$new")")
}
# The smoke suite that came with a system: this script is of the running one, whose suite would judge a commit that removes
# a service (and its check) by the check, and roll it back for ever. Where it has none (before AINF-675): the one here.
suite_of() { local s=$1/sw/share/dotfiles-deploy/post-deploy-check.sh; if [ -f "$s" ]; then readlink -f "$s"; else echo "$LIB/post-deploy-check.sh"; fi; }
# The farm wait + downloads can push the switch past the next :00, so build first and check the dumps right before the
# switch, which then only re-evaluates. Same attribute and flags as nixos-rebuild-ng's switch (services.py/models.py:
# <flake>#nixosConfigurations."<P>".config.system.build.toplevel, --impure); rooted under $STATE until the switch.
# Recorded per rev: a laptop retries every 3 h and must not send the same failure each time (read before the reset).
switch_failed() { echo "$HEAD $(date +%s) $1" > "$STATE/switch-failed"; }
# Rollback target = the system running now, not the highest generation: after one rollback the bad generation is still
# the highest, and the next failed deploy "rolled back" into it (AINF-637 §2). PRE_GEN is for messages only. Taken before
# the build: the deploy lock (shared with install.sh) keeps anything else from switching meanwhile.
PRE_SYS=$(readlink -f "$CUR_SYS"); PRE_GEN=$(gen_of "$PRE_SYS")
log "building ${HEAD:0:8}"; EVALUATED=1
if ! BUILT=$(nix --extra-experimental-features 'nix-command flakes' build --impure --print-out-paths --out-link "$STATE/candidate" \
        "$SCRIPT_DIR#nixosConfigurations.\"$PROFILE\".config.system.build.toplevel"); then
    switch_failed "build failed"; log "build FAILED"
    tg "<b>autoSystemDeploy $PROFILE</b>: build of ${HEAD:0:8} failed, nothing changed (log: $LOG)"; notify_deploy failed "build failed, nothing changed"; metrics 0; exit 1
fi
stateful_diff; snapshot_stateful
wait_backups
# The owner's ROOTLESS daemon, explicitly: runuser has no DOCKER_HOST, so a bare `docker` hit the rootful
# socket — 0 on the VPS (check blind) and the rootful count on the NAS, where an on-demand llama-server
# stopped by the switch rolled a good deploy back (2026-11-05).
# services that must be up after the switch only if they were before it (post-deploy-check.sh --probe-pre)
PRE_UP=$(DOTFILES_DIR="$SCRIPT_DIR" DOTFILES_OWNER="$OWNER" bash "$(suite_of "$BUILT")" --profile "$PROFILE" --probe-pre 2>/dev/null | tail -1)
export PRE_UP
PRE_CONTAINERS=$(as_owner env DOCKER_HOST="unix:///run/user/$(id -u "$OWNER")/docker.sock" docker ps -q 2>/dev/null | wc -l || echo "")
# units already failed before the switch are not the switch's fault (YOGA boots with a failed NFS mount when off-tailnet)
export PRE_FAILED_UNITS="$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
# the owner's failed user units: the suite warns only about new ones; lock-status.json keeps them for the second pass
PRE_FAILED_USER=$(timeout 10 "$(ru_path)" -u "$OWNER" -- env XDG_RUNTIME_DIR="/run/user/$(id -u "$OWNER")" systemctl --user --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
export PRE_FAILED_USER
pg_log_mark
log "nixos-rebuild switch (gen $PRE_GEN → ?)"
# Output kept in a file to classify a failure (2>&1: switch-to-configuration's output, the inhibitor text included, comes
# on stderr: pre-switch-check.nix wraps each check in `( … ) >&2`, nixos-rebuild-ng runs it with stdout=sys.stderr); tee
# keeps it in the log. nixos-rebuild sets the profile before switch-to-configuration runs, so a refused or failed
# activation leaves the profile on the new generation.
SW_OUT="$STATE/switch.out"; SWITCH_T0=$(date +%s)
nixos-rebuild switch --flake "$SCRIPT_DIR#$PROFILE" --impure 2>&1 | tee "$SW_OUT"; src=${PIPESTATUS[0]}
rm -f "$STATE/candidate"
if [ "$src" != 0 ]; then
    # nixos-rebuild runs switch-to-configuration under `systemd-run --pipe`. `systemctl start` lost its D-Bus connection
    # on a systemd re-exec while its unit kept running (VPS 2026-10-26, auto-deploy.nix); systemd-run may return early the
    # same way (not measured), so classify only once that unit has ended.
    w=0; while [ "$w" -lt 600 ] && [ -n "$(busy_units nixos-rebuild-switch-to-configuration.service)" ]; do sleep 10; w=$((w + 10)); done
    if [ -n "$(busy_units nixos-rebuild-switch-to-configuration.service)" ]; then
        # it may still activate the new system: restoring the profile now would leave running ≠ profile ≠ boot default
        log "switch exited $src but switch-to-configuration still runs after ${w}s — not touching anything"
        tg "<b>autoSystemDeploy $PROFILE</b>: switch of ${HEAD:0:8} still running after ${w}s (nixos-rebuild exited $src) — not touching anything, check by hand (log: $LOG)"
        notify_deploy failed "switch still running after ${w}s, check by hand"; metrics 0; exit 1
    fi
    if [ "$(readlink -f "$CUR_SYS")" != "$PRE_SYS" ]; then
        # activated (exit 4 = some unit failed to start): the suite decides, like a clean switch
        log "switch exited $src after activating $(readlink -f "$CUR_SYS") — running the checks"; NOTES+=("switch exited $src")
    elif grep -qF 'There are changes to critical components of the system' "$SW_OUT"; then
        # nixpkgs switchable-system.nix pre-switch check: refused before the bootloader and the activation
        inh=$(grep -E '^[^ ]+ : .* -> ' "$SW_OUT" | head -3 | tr '\n' ';' | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')
        restore_profile; switch_failed "switch inhibitor"; lock_phase blocked
        log "switch refused by a switch inhibitor (${inh%;}) — needs a boot-mode deploy"
        tg "<b>autoSystemDeploy $PROFILE</b>: ${HEAD:0:8} refused by a switch inhibitor (${inh%;}) — needs a boot-mode deploy (install.sh -b) + reboot. Still on gen $PRE_GEN. Log: $LOG"
        notify_deploy failed "switch inhibitor: needs install.sh -b + reboot"; metrics 0; exit 1
    else
        # Not activated, but switch-to-configuration-ng installs the bootloader (new boot default) before it exits 100 on an
        # init-interface change, and a stop-phase error leaves units stopped; /run/current-system only moves at the end of
        # the activate script. So when the profile had moved, re-apply PRE_SYS (boot default + units) and check it.
        why="switch failed ($src), nothing activated"; [ "$src" = 100 ] && why="new init interface: needs install.sh -b + reboot"
        cool=0
        if [ "$(readlink -f "$SYS_PROFILE")" != "$PRE_SYS" ]; then
            restore_profile
            "$PRE_SYS/bin/switch-to-configuration" switch || log "re-applying $PRE_SYS returned $?"
            sleep 20
            if DOTFILES_DIR="$SCRIPT_DIR" DOTFILES_OWNER="$OWNER" bash "$(suite_of "$PRE_SYS")" --profile "$PROFILE" --pre-containers "$PRE_CONTAINERS" --quiet; then
                why+="; gen $PRE_GEN re-applied, checks green"
            else why+="; gen $PRE_GEN re-applied, checks FAILING — needs a human"; cool=1; date +%s > "$STATE/cooldown"; fi
        else why+="; still on gen $PRE_GEN"; fi
        switch_failed "switch exit $src"; log "switch FAILED: $why"
        [ "$src" = 100 ] && lock_phase blocked
        tg "<b>autoSystemDeploy $PROFILE</b>: ${HEAD:0:8}: $why$([ "$cool" = 1 ] && echo ". Auto deploys paused until rm $STATE/cooldown"). Log: $LOG"
        notify_deploy failed "$why"; metrics 0; exit 1
    fi
fi
[ "$(readlink -f "$SYS_PROFILE")" = "$BUILT" ] || log "note: the switch activated $(readlink -f "$SYS_PROFILE"), the pre-build gave $BUILT"
rm -f "$STATE/switch-failed"
NEW_GEN=$(current_generation)
# 5. home-manager as the owner (the profile's own hm binary, like install.sh). Not critical (AINF-637 plan §7): a failure
# or a missing binary becomes a note and status warn, never a rollback.
HM=${AUTODEPLOY_HM:-$OWNER_HOME/.local/state/nix/profiles/home-manager/home-path/bin/home-manager}
# --impure like install.sh and sync-user.sh, as a safeguard: a profile's builtins.pathExists on a machine-local file is
# false under pure eval and the setting silently comes out empty (AINF-626: Aga's Plane MCP key, then read from
# ~/.secrets/plane-mcp.nix, vanished from ~/.claude/mcp-env after every autodeploy). No HM setting reads one today.
if [ -x "$HM" ]; then
    hrc=0; as_owner "$HM" switch --flake "$SCRIPT_DIR#$PROFILE" --impure -b backup || hrc=$?
    [ "$hrc" = 0 ] || { log "home-manager switch exited $hrc (system kept)"; NOTES+=("home-manager switch exited $hrc (system kept)"); }
else log "no home-manager binary at $HM — skipped"; NOTES+=("home-manager skipped: no binary at $HM"); fi
# 5b. extra login accounts (AUTODEPLOY_EXTRA_HOMES="user:HMProfile ...", from extraLoginUsers.hmProfile): the owner
# builds (the checkout is in the owner's 0700 home, the user cannot read it), the user activates the store path.
# Pure eval (no --impure here): a profile built here must not read machine-local files, or they come out empty (AINF-626).
# "user:HMProfile:enc" (AINF-628, fscrypt home): while that home is not "Unlocked: Yes" (or home-lock is locking it) the
# activation would fail on ENOKEY/ENOENT every week; the generation is built, pinned as a direct GC root and recorded in
# $PENDING/<user> instead, with no failure alert. It is activated by the first deploy that finds the home unlocked.
PENDING=$STATE/pending-home; PINS=/nix/var/nix/gcroots/encrypted-homes
home_unlocked() { # USER HOME → 0 when readable; same rule as fscrypt-home-lib.nix unlockedCheck
    [ -e "/run/home-lock/$1.locking" ] && return 1
    local a; a=$(lsattr -d "$2" 2>/dev/null) || return 1
    case ${a%% *} in *E*) ;; *) return 0 ;; esac
    [ "$(fscrypt status "$2" 2>/dev/null | sed -n 's/^Unlocked: //p')" = Yes ]
}
for spec in ${AUTODEPLOY_EXTRA_HOMES:-}; do
    xu=${spec%%:*}; xp=${spec#*:}; xenc=""
    case $xp in *:enc) xp=${xp%:enc}; xenc=1 ;; esac
    xh=$(getent passwd "$xu" | cut -d: -f6)
    [ -n "$xh" ] || { log "extra home $xu: no such user"; continue; }
    xact=$(as_owner nix build --no-link --print-out-paths "$SCRIPT_DIR#homeConfigurations.$xp.activationPackage" | grep -- '-home-manager-generation$' | head -n1)
    if [ -n "$xenc" ] && [ -n "$xact" ] && ! home_unlocked "$xu" "$xh"; then
        mkdir -p "$PENDING" "$PINS"
        ln -sfn "$xact" "$PINS/$xu-pending" && printf '%s\n' "$xact" > "$PENDING/$xu"
        log "home-manager $xu ($xp): home locked, activation deferred ($xact)"
        continue
    fi
    # HOME_MANAGER_BACKUP_EXT = the owner's `-b backup`: without it a plain file where HM wants a link (Plasma rewrites
    # mimeapps.list) stops checkLinkTargets and the whole activation exits 1.
    if [ -n "$xact" ] && [ -x "$xact/activate" ] && ru -u "$xu" -- env HOME="$xh" USER="$xu" HOME_MANAGER_BACKUP_EXT=backup "$xact/activate"; then
        log "home-manager $xu ($xp) activated"
        [ -n "$xenc" ] && rm -f "$PENDING/$xu" "$PINS/$xu-pending"
    else log "home-manager $xu ($xp) FAILED (system kept)"; NOTES+=("home-manager of $xu ($xp) failed (system kept)"); fi
done

# 6. smoke suite → rollback once, then cooldown
sleep 20
# rc captured before any if: after `if cmd; then …; fi` with no else, $? is 0, so the "network-degraded
# only" branch below never ran and a degraded-network deploy rolled back (NAS 2026-10-29: Self.Online was
# false right after an S3 resume).
# the suite's "WARN: …" lines (warn-level checks, plan §7) become notes; they never change its exit code
DOTFILES_DIR="$SCRIPT_DIR" DOTFILES_OWNER="$OWNER" bash "$(suite_of "$BUILT")" --profile "$PROFILE" --pre-containers "$PRE_CONTAINERS" | tee "$STATE/suite.out"
rc=${PIPESTATUS[0]}
while IFS= read -r w; do NOTES+=("check: ${w#WARN: }"); done < <(grep '^WARN: ' "$STATE/suite.out")
# AINF-637 phase 5: what the next boot brings (info, status unchanged); a kernel change becomes a Plane ticket on the VPS
reboot_note() {
    [ "${AUTODEPLOY_REBOOT_NOTE:-0}" = 1 ] || return 0
    local n; n=$(REBOOT_BOOTED=${AUTODEPLOY_BOOTED_SYSTEM:-/run/booted-system} REBOOT_PROFILE=$SYS_PROFILE bash "$(dirname "$(readlink -f "$0")")/reboot-signal.sh" note 2>/dev/null)
    [ -z "$n" ] || { log "$n"; INFO+=("$n"); }
}
[ "$rc" = 1 ] || { stateful_notes; reboot_note; }
if [ "$rc" = 0 ]; then
    st=ok; [ ${#NOTES[@]} = 0 ] || st=warn
    log "checks green — deployed ${HEAD:0:8} (gen $PRE_GEN → $NEW_GEN)${NOTES[*]:+ with notes: $(notes)}"; write_last_deploy "$st"
    [ -f "$STATE/cooldown" ] && { rm -f "$STATE/cooldown"; log "cooldown stamp removed (green forced deploy)"; }
    lock_phase deployed; notify_deploy "$st" "$(notes)"; metrics 1; exit 0
fi
if [ "$rc" = 2 ]; then
    NOTES=("network checks degraded" "${NOTES[@]}")
    # kept like a green deploy: the network checks never roll back, the second pass (plan §3.4) proves the lock
    log "network-degraded checks only — keeping the new generation"; write_last_deploy warn; lock_phase deployed; notify_deploy warn "$(notes)"; metrics 1; exit 0
fi
log "critical checks FAILED — rolling back to $PRE_SYS (gen $PRE_GEN)"
if [ -n "$PRE_SYS" ] && [ -x "$PRE_SYS/bin/switch-to-configuration" ]; then
    restore_profile || true
    "$PRE_SYS/bin/switch-to-configuration" switch || log "rollback switch returned $?"
    sleep 20
    if DOTFILES_DIR="$SCRIPT_DIR" DOTFILES_OWNER="$OWNER" bash "$(suite_of "$PRE_SYS")" --profile "$PROFILE" --pre-containers "$PRE_CONTAINERS" --quiet; then back="checks green again on gen $PRE_GEN"; else back="checks STILL failing on gen $PRE_GEN — needs a human"; fi
else back="no previous system to roll back to ($CUR_SYS was '$PRE_SYS')"; fi
# a migrated schema stays migrated: the old binary may refuse it (plan §6); restoring is a human decision
[ -z "$STATEFUL" ] || back+=". Stateful versions changed ($STATEFUL): the rollback may not restore those services$([ -n "$SNAP_DIR" ] && echo ", snapshot in $SNAP_DIR" || echo ", no snapshot taken")"
date +%s > "$STATE/cooldown"; lock_phase failed
tg "<b>autoSystemDeploy $PROFILE</b>: ${HEAD:0:8} ROLLED BACK — $back. Auto deploys paused until rm $STATE/cooldown. Log: $LOG"
NOTES=("$back" "${NOTES[@]}"); notify_deploy rollback "$(notes)"
metrics 0
exit 1
