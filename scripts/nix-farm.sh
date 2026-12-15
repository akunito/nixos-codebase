#!/usr/bin/env bash
# nix-farm — build every fleet profile's system closure on VPS_PROD so harmonia serves the fleet
# (AINF-505 phase 1: build-only, no lock commit). Driven by system/app/nix-build-farm.nix:
#   nix-farm.sh poll      — called by the timer: fetch origin/<branch>; build the head rev if it is new
#   nix-farm.sh build REV — build every profile at REV (gcroot per profile+rev, status, metrics, Telegram)
#   nix-farm.sh prune     — keep the last FARM_KEEP_REVS revs per profile, drop older out-links
#   nix-farm.sh status    — print the status files
#   nix-farm.sh weekly    — phase 2: bump the lock (FARM_UPDATE_INPUTS), build every profile with it and,
#                           if all are green and FARM_COMMIT=1, commit flake.lock as the bot and push to main
#   nix-farm.sh rollout   — AINF-637: collect the rings' lock phases from Prometheus into the rollout record (timer);
#                           with FARM_REVERT=1 a failed ring of the bot's weekly lock reverts it on main
#   nix-farm.sh candidate — AINF-637 lock-rollout: weekly's bump + build, never committed (exit 3 = lock unchanged)
#   nix-farm.sh candidate-lock — print the last candidate's flake.lock
# Runs as root (Telegram + git-crypt key handling); git/nix work runs as the farm user via runuser.
# Environment (set by the unit): FARM_HOME FARM_USER FARM_REPO FARM_BRANCH FARM_PROFILES FARM_CORES
# FARM_MAX_JOBS FARM_KEEP_REVS FARM_MIN_FREE_GB FARM_GITCRYPT_KEY FARM_PROM_DIR
set -euo pipefail

HOME_DIR=${FARM_HOME:-/var/lib/nix-farm}
USER_NAME=${FARM_USER:-nix-farm}
REPO=${FARM_REPO:-}
BRANCH=${FARM_BRANCH:-main}
PROFILES=${FARM_PROFILES:-}
CORES=${FARM_CORES:-4}
MAX_JOBS=${FARM_MAX_JOBS:-1}
KEEP=${FARM_KEEP_REVS:-3}
MIN_FREE_GB=${FARM_MIN_FREE_GB:-50}
GITCRYPT_KEY=${FARM_GITCRYPT_KEY:-$HOME_DIR/git-crypt.key}
PROM_DIR=${FARM_PROM_DIR:-/var/lib/prometheus-node-exporter/textfile}
UPDATE_INPUTS=${FARM_UPDATE_INPUTS:-}
COMMIT=${FARM_COMMIT:-0}
PUSH_KEY=$HOME_DIR/.ssh/push_ed25519   # write key of the nix-farm Gitea user (phase 2); the read-only deploy key is id_ed25519
SRC=$HOME_DIR/src
ROOTS=$HOME_DIR/gcroots
STATUS=$HOME_DIR/status
LOGS=$HOME_DIR/log
NOTIFY=${FARM_NOTIFY:-/run/current-system/sw/bin/infra-notify}   # overridable: scripts/tests/nix-farm-test.sh must never reach the real relay
RUN_DIR=${FARM_RUN_DIR:-/run/nix-farm}
IO_PSI=${FARM_IO_PSI:-/proc/pressure/io}
# in /run (root-only), not in the farm user's home: root must not open a file in a directory that user owns
# (it could plant a symlink, hold the lock for ever or unlink it)
LOCK_FILE=${FARM_LOCK_FILE:-/run/nix-farm.lock}
LOCK_WAIT=${FARM_LOCK_WAIT:-7200}
# The rollout record has its own lock (fd 7), separate from the checkout's: the collector must run while a poll, candidate
# or weekly build holds the farm lock for half an hour, or ring phases stall and lock-rollout's 20-min wait stops the chain
# (phase-6 audit). Every writer of rollout.json takes it: rollout_open/rollout_after (inside farm-locked runs: farm lock
# first, then this one, always in that order) and the collector (this one only).
ROLLOUT_LOCK_FILE=${FARM_ROLLOUT_LOCK_FILE:-${LOCK_FILE%.lock}-rollout.lock}
# what a farm run waits for that lock: above the collector's worst case while it reverts (revert_in, 16 min); the poll and
# weekly units allow hours
ROLLOUT_LOCK_WAIT=${FARM_ROLLOUT_LOCK_WAIT:-1200}
CAND_KEEP_HOURS=${FARM_CAND_KEEP_HOURS:-48}   # a candidate's gcroots are exempt from prune at least this long (a manual one waits for a human); they go at the first prune after that, i.e. the next build
CAND_ID=""; CAND_BASE=""
# meta.json records source (manual|weekly), the inputs bumped and the ones requested: lock-rollout takes a candidate only
# when it is the manual one it asked for (a Friday weekly finishing meanwhile is not it).
# `candidate` (nix-farm-candidate-now, AINF-637 plan §4): a human's candidate for lock-rollout. Never committed, whatever
# FARM_COMMIT says; inputs from FARM_CANDIDATE_INPUTS (root-written env file); no Telegram on green (the human waits on it).
MANUAL=0; WK="nix-farm weekly"
# Rollout record (AINF-637 plan §3.1): rings = the autoSystemDeploy nodes; empty = no record, no collector.
# In status/rollout/, not status/: write_index/write_metrics/prune treat every status/*.json as a profile file.
RINGS=${FARM_ROLLOUT_RINGS:-}
# the rings that some node's autoSystemDeployLockAfter names: only these decide "done" (empty = every ring). The others
# (laptops: no second pass, YOGA never n/a, LAPTOP_A not scraped) are recorded for information, also after "done"
# (AINF-701: they deploy a day or more after it; the collector keeps following them, see rollout_collect).
GATE_RINGS=${FARM_ROLLOUT_GATE_RINGS:-$RINGS}
# AINF-706: "PROFILE=instance …", the Prometheus instance of each ring's own node_exporter (grafana.nix: target name, job
# "<instance>_node"; the VPS's own exporter is instance "monitoring", job "monitoring_node"). A phase sample counts only
# from that ring's own scrape: the textfile dirs are root:wheel 0775 on VPS/NAS/DESK, so any wheel process on any scraped
# host could otherwise write profile="NAS_PROD" and forge confirmed or failed. Prometheus keeps the target's
# instance/job (no honor_labels anywhere: an exported instance/job becomes exported_instance/exported_job). A ring with
# no entry never counts (fail closed); nix-build-farm.nix asserts every ring has one that names a scrape target.
INSTANCES=${FARM_ROLLOUT_INSTANCES:-}
ROLLOUT_DIR=$STATUS/rollout
ROLLOUT=$ROLLOUT_DIR/rollout.json
PROM_API=${FARM_PROM_API:-http://127.0.0.1:9090}   # "file:PATH" = a saved query response (tests); the cooldown query reads PATH.cooldown
# AINF-637 phase 7, both off by default: REVERT = a failed ring of the bot's weekly lock commits the previous lock back to
# main (nixBuildFarmRevert); ROLLOUT_ALERTS = one Telegram line when a record is done and one when it is still rolling after
# STALL_HOURS (nixBuildFarmRolloutAlerts). The record carries "stalled" either way (waybar reads it).
REVERT=${FARM_REVERT:-0}; ROLLOUT_ALERTS=${FARM_ROLLOUT_ALERTS:-0}; STALL_HOURS=${FARM_ROLLOUT_STALL_HOURS:-54}
REVERT_RETRY_SECS=${FARM_REVERT_RETRY_SECS:-600}; REVERT_MAX_TRIES=${FARM_REVERT_MAX_TRIES:-6}
# *-source copies are deleted after every build; a concurrent eval of the same tree holds a temp root on the
# same path (same content = same store path), so the delete is retried SOURCE_TRIES x SOURCE_RETRY_SECS (default 10 x 30 s, longer than a node deploy's eval).
SOURCE_TRIES=${FARM_SOURCE_TRIES:-10}; SOURCE_RETRY_SECS=${FARM_SOURCE_RETRY_SECS:-30}; STORE_DIR=${FARM_STORE_DIR:-/nix/store}

# 9>&-: children never inherit the farm lock (fd 9, farm_lock). A detached `git gc --auto` or anything else that
# outlives this script would otherwise keep the lock held after the run ended.
as_farm() { runuser -u "$USER_NAME" -- "$@" 9>&- 7>&-; }
# One lock for every entry point that touches $SRC (AINF-637). The `systemctl is-active` tests it replaces never
# serialised anything: a running oneshot is "activating", for which is-active returns 3 (measured, systemd 260:
# system/app/nas-services.nix), so a push to main during the weekly build let the poll check out another rev in the
# checkout that held the candidate lock. $1 = seconds to wait (0 = fail at once). Returns 0 = held, 1 = busy,
# 2 = the lock file cannot be opened. That needs its own code: bash does not exit when an `exec` redirection fails,
# even under set -e, and flock on the missing fd then reads as "someone else holds it" on every run (measured).
farm_lock() {
    ( umask 077; : >>"$LOCK_FILE" ) 2>/dev/null || return 2
    exec 9<"$LOCK_FILE" || return 2
    if [ "$1" = 0 ]; then flock -n 9 || return 1; else flock -w "$1" 9 || return 1; fi
}
# $1 = seconds to wait, then the command, run in a subshell holding the rollout lock; 75 = busy, 2 = cannot open it
with_rollout_lock() {
    local w=$1; shift
    ( umask 077; : >>"$ROLLOUT_LOCK_FILE" ) 2>/dev/null || { log "cannot open the rollout lock $ROLLOUT_LOCK_FILE"; return 2; }
    ( flock -w "$w" 7 || exit 75; "$@" ) 7<"$ROLLOUT_LOCK_FILE"
}
# take the lock or leave: $1 = wait seconds, $2 = exit code when busy, $3 = what to say when busy
take_lock() {
    local rc=0; farm_lock "$1" || rc=$?
    [ "$rc" = 0 ] && return 0
    if [ "$rc" = 2 ]; then log "cannot open the farm lock $LOCK_FILE — nothing done"; exit 1; fi
    log "$3"; exit "$2"
}
# status file of one profile build; a failed build keeps the previous out path and last_success
write_status() { # file profile rev status duration out lock_sha
    python3 - "$@" "$CAND_ID" "$CAND_BASE" <<'PY'
import json,sys,time,os
def atomic(p,s):
    import tempfile; fd,t=tempfile.mkstemp(dir=os.path.dirname(p) or ".",prefix=".%s." % os.path.basename(p)); os.fchmod(fd,0o644)
    with os.fdopen(fd,"w") as o: o.write(s); o.flush(); os.fsync(o.fileno())
    os.replace(t,p)
f,p,rev,st,dur,out,lock,cand,base=sys.argv[1:10]
prev={}
if os.path.exists(f):
    try: prev=json.load(open(f))
    except Exception: prev={}
now=int(time.time()); ok=st=="ok"
d={"profile":p,"rev":rev,"status":st,"duration":int(dur),"finished":now,"lock_sha":lock,
   "last_success":now if ok else prev.get("last_success",0),"out":out if ok else prev.get("out","")}
if cand: d["cand"]=cand; d["base"]=base
atomic(f,json.dumps(d))
PY
}
log() { echo "[$(date '+%F %T')] $*"; }
notify() { [ -x "$NOTIFY" ] && "$NOTIFY" send "$1" >/dev/null 2>&1 9>&- || true; }
# ssh for the farm user: its own deploy key, BatchMode (host keys are pinned system-wide)
export GIT_SSH_COMMAND="ssh -i $HOME_DIR/.ssh/id_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10"

ensure_checkout() {
    [ -d "$SRC" ] && chmod 700 "$SRC"   # also repairs a checkout made before this guard existed
    if [ ! -d "$SRC/.git" ]; then
        log "cloning $REPO into $SRC"
        as_farm git clone -q --branch "$BRANCH" "$REPO" "$SRC"
        chmod 700 "$SRC"   # the unlocked checkout holds the real secrets: never group/world readable
        # git-crypt needs the key readable by the farm user; unlock once, the worktree stays unlocked
        as_farm git -C "$SRC" crypt unlock "$GITCRYPT_KEY"
        log "checkout ready and unlocked"
    fi
}

head_rev() {
    as_farm git ls-remote "$REPO" "refs/heads/$BRANCH" 2>"$LOGS/ls-remote.err" | cut -f1
}

last_built_rev() {
    cat "$STATUS/last_rev" 2>/dev/null || echo ""
}

# A head whose run had failures is retried, but at most once per hour (a persistently broken
# profile must not cost a full evaluation every minute); a fully green head is never rebuilt.
should_build() {
    local rev=$1 now; now=$(date +%s)
    [ "$rev" = "$(last_built_rev)" ] && return 1
    if [ "$rev" = "$(cat "$STATUS/last_attempt_rev" 2>/dev/null)" ]; then
        local ts; ts=$(cat "$STATUS/last_attempt_ts" 2>/dev/null || echo 0)
        [ $((now - ts)) -lt 3600 ] && return 1
    fi
    return 0
}

write_index() {
    # served read-only by nginx-local (farm.local): what head/lock the farm built and the per-profile result
    python3 - "$STATUS" <<'PY'
import json,sys,os,glob,time
def atomic(p,s):
    import tempfile; fd,t=tempfile.mkstemp(dir=os.path.dirname(p) or ".",prefix=".%s." % os.path.basename(p)); os.fchmod(fd,0o644)
    with os.fdopen(fd,"w") as o: o.write(s); o.flush(); os.fsync(o.fileno())
    os.replace(t,p)
st=sys.argv[1]; lr=os.path.join(st,"last_rev")
out={"generated":int(time.time()),"last_rev":open(lr).read().strip() if os.path.exists(lr) else "","profiles":{}}
for f in glob.glob(os.path.join(st,"*.json")):
    if f.endswith("index.json"): continue
    try: d=json.load(open(f))
    except Exception: continue
    out["profiles"][d["profile"]]={k:d.get(k) for k in ("status","rev","lock_sha","duration","finished","last_success")}
out["candidate"]={}; out["candidate_meta"]={}
for f in glob.glob(os.path.join(st,"candidate","*.json")):
    try: d=json.load(open(f))
    except Exception: continue
    if os.path.basename(f)=="meta.json": out["candidate_meta"]=d; continue
    if "profile" not in d: continue
    out["candidate"][d["profile"]]={k:d.get(k) for k in ("status","lock_sha","duration","finished","cand","base")}
# AINF-637: the rollout record the nodes' lock gate reads (base_out/after_out stay internal)
try:
    r=json.load(open(os.path.join(st,"rollout","rollout.json")))
    out["rollout"]={k:r.get(k) for k in ("lock_sha","prev_lock_sha","commit","first_seen","mode","state","rings","gate_rings","would_revert","collected","note","revert","reverted","stalled","prev_state")}
except Exception: pass
atomic(os.path.join(st,"index.json"),json.dumps(out))
PY
    chown "$USER_NAME:$USER_NAME" "$STATUS/index.json" 2>/dev/null || true
    # `if`, not `[ -d … ] && install`: as the function's last command a false test made the whole run exit 1 under set -e
    # copy + rename: the collector and a build may both publish, and nginx must never serve a half-written file
    if [ -d "$RUN_DIR" ]; then
        local t=""
        if t=$(mktemp "$RUN_DIR/.index.json.XXXXXX") && install -m 0444 "$STATUS/index.json" "$t" && mv -f "$t" "$RUN_DIR/index.json"; then :
        else rm -f "$t"; log "could not publish $RUN_DIR/index.json"; fi
    fi
}

write_metrics() {
    write_index
    # One line per profile from the status files + farm-wide facts. Atomic rename.
    local tmp="$PROM_DIR/nix_farm.prom.tmp"
    [ -d "$PROM_DIR" ] || return 0
    {
        echo "# HELP nix_farm_last_status 1 = last build of the profile succeeded, 0 = failed"
        echo "# TYPE nix_farm_last_status gauge"
        echo "# HELP nix_farm_last_success_timestamp Unix time of the last successful build per profile"
        echo "# TYPE nix_farm_last_success_timestamp gauge"
        echo "# HELP nix_farm_last_duration_seconds Duration of the last build per profile"
        echo "# TYPE nix_farm_last_duration_seconds gauge"
        for f in "$STATUS"/*.json; do
            [ -f "$f" ] || continue
            [ "$(basename "$f")" = index.json ] && continue
            python3 - "$f" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); p=d["profile"]
print(f'nix_farm_last_status{{profile="{p}"}} {1 if d["status"]=="ok" else 0}')
print(f'nix_farm_last_success_timestamp{{profile="{p}"}} {d.get("last_success",0)}')
print(f'nix_farm_last_duration_seconds{{profile="{p}"}} {d.get("duration",0)}')
PY
        done
        echo "# HELP nix_farm_last_run_timestamp Unix time the farm last finished a run (any result)"
        echo "# TYPE nix_farm_last_run_timestamp gauge"
        echo "nix_farm_last_run_timestamp $(date +%s)"
        echo "# HELP nix_farm_roots_bytes Apparent size of the closures rooted by the farm"
        echo "# TYPE nix_farm_roots_bytes gauge"
        echo "nix_farm_roots_bytes $(find "$ROOTS" -type l -print0 2>/dev/null | xargs -0 -r readlink -f | xargs -r nix path-info -S 2>/dev/null | awk '{s+=$2} END{print s+0}')"
        echo "# HELP nix_farm_source_in_store 1 when a decrypted copy of the repo is still in /nix/store after the run"
        echo "# TYPE nix_farm_source_in_store gauge"
        echo "nix_farm_source_in_store ${SOURCE_LEAK:-0}"
    } > "$tmp" && mv "$tmp" "$PROM_DIR/nix_farm.prom"
}

build_rev() {
    local rev=$1
    [ -n "$REPO" ] && [ -n "$PROFILES" ] || { echo "FARM_REPO/FARM_PROFILES unset — run through the unit or the nix-farm wrapper"; return 2; }
    ensure_checkout
    as_farm mkdir -p "$ROOTS" "$STATUS"
    mkdir -p "$LOGS"
    chown -R "$USER_NAME:$USER_NAME" "$ROOTS" "$STATUS"   # dirs made by root in early runs blocked nix's out-link (measured 2026-10-24)
    local free_gb; free_gb=$(df -BG --output=avail /nix/store | tail -1 | tr -dc '0-9')
    if [ "${free_gb:-0}" -lt "$MIN_FREE_GB" ]; then
        log "only ${free_gb} GB free in /nix/store (< $MIN_FREE_GB) — not building"; notify "nix-farm: skipped $rev — ${free_gb} GB free in /nix/store"; return 1
    fi
    local io; io=$(awk '/^full/{split($3,a,"="); print int(a[2])}' "$IO_PSI" 2>/dev/null || echo 0)
    if [ "${io:-0}" -gt 10 ]; then log "io pressure full avg60=${io}% — not building now"; return 1; fi

    if [ "$rev" != "worktree" ]; then
        # not fatal: origin can go away between the poll's ls-remote and this fetch (Gitea restarting); the head is
        # not marked built, so the next poll retries
        as_farm git -C "$SRC" fetch -q origin "$BRANCH" || { log "fetch of origin failed — not building $rev now"; return 1; }
        # -f, and an unfinished rebase dropped first: a weekly that was killed (timeout, OOM) leaves the candidate
        # lock modified here, and a plain checkout carries it along — the poll then built main WITH the candidate
        # lock and published it as "ok" under the committed rev (measured). Nothing in this checkout is anyone's work.
        as_farm git -C "$SRC" rebase --abort 2>/dev/null || true
        as_farm git -C "$SRC" checkout -q -f --detach "$rev"
    fi
    local short=${rev:0:8} ok=0 fail=0 failed_list="" t0 t1 out lock
    # a candidate (weekly, uncommitted lock) keeps its results apart: consumers (waybar, index.json
    # "profiles") must keep seeing the last COMMITTED head. Its root and status files carry the candidate id,
    # so a reader can tell this run's results from an older candidate's.
    local sdir=$STATUS
    if [ "$rev" = "worktree" ]; then short="cand-${CAND_ID:?candidate id}"; sdir=$STATUS/candidate; as_farm mkdir -p "$sdir"; else CAND_ID=""; CAND_BASE=""; fi
    lock=$(as_farm git -C "$SRC" hash-object flake.lock)
    if [ "$rev" != "worktree" ]; then with_rollout_lock "$ROLLOUT_LOCK_WAIT" rollout_open "$rev" "$lock" human || log "rollout: record not opened for ${lock:0:8}"; fi
    log "building ${PROFILES} at $short (cores=$CORES max-jobs=$MAX_JOBS)"
    for p in $PROFILES; do
        t0=$(date +%s)
        as_farm mkdir -p "$ROOTS/$p"   # nix (as the farm user) creates the out-link here: must be its dir, not root's
        if out=$(as_farm nix build --no-link --print-out-paths --impure --cores "$CORES" --max-jobs "$MAX_JOBS" \
                 --out-link "$ROOTS/$p/$short" "$SRC#nixosConfigurations.$p.config.system.build.toplevel" \
                 2>"$LOGS/$p-$short.log"); then
            t1=$(date +%s)
            # not `&&` in the if above: a status file that cannot be written must count as a failure, or last_rev
            # would advance while the status still names the old rev (this function also runs with errexit off)
            if write_status "$sdir/$p.json" "$p" "$rev" ok "$((t1-t0))" "$out" "$lock"; then ok=$((ok+1)); log "  $p ok in $((t1-t0))s → $out"
            else fail=$((fail+1)); failed_list="$failed_list $p"; log "  $p built but its status file could not be written"; fi
        else
            t1=$(date +%s); fail=$((fail+1)); failed_list="$failed_list $p"
            write_status "$sdir/$p.json" "$p" "$rev" failed "$((t1-t0))" "" "$lock" || true
            log "  $p FAILED in $((t1-t0))s — tail of $LOGS/$p-$short.log:"; tail -5 "$LOGS/$p-$short.log" | sed 's/^/    /'
        fi
    done
    if [ "$rev" != "worktree" ]; then
        echo "$rev" > "$STATUS/last_attempt_rev"; date +%s > "$STATUS/last_attempt_ts"
        [ "$fail" -eq 0 ] && echo "$rev" > "$STATUS/last_rev"
        with_rollout_lock "$ROLLOUT_LOCK_WAIT" rollout_after "$rev" "$lock" || log "rollout: after_out not recorded"
    fi
    BUILD_FAILED=$fail

    # The flake evaluation copied the DECRYPTED tree into /nix/store (world-readable, and harmonia
    # serves any path by hash). With keep-derivations=false nothing live references it: delete it.
    SOURCE_LEAK=0
    local srcpath try s alive=""; srcpath=$(as_farm nix flake metadata --json --impure "$SRC" 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin).get("path",""))' || true)
    # plus every decrypted copy of this repo, whoever made it (akunito's own install.sh evals leave one per
    # deploy: 34 of them were on the VPS on 2026-10-24, all servable by harmonia)
    for try in $(seq 1 "$SOURCE_TRIES"); do
        alive=""
        if [ -n "$srcpath" ] && [ -e "$srcpath" ]; then nix store delete "$srcpath" >/dev/null 2>&1 || alive="$srcpath"; fi
        for s in "$STORE_DIR"/*-source; do
            [ -f "$s/secrets/domains.nix" ] || continue
            nix store delete "$s" >/dev/null 2>&1 || alive+=" $s"
        done
        [ -z "$alive" ] && break
        [ "$try" -lt "$SOURCE_TRIES" ] && sleep "$SOURCE_RETRY_SECS"
    done
    [ -n "$alive" ] && { SOURCE_LEAK=1; log "WARNING: decrypted source copy still alive after $SOURCE_TRIES tries:$alive (nix-store --query --roots as root; never name the path in a sudo command line: SUDO_COMMAND in /proc/*/environ is itself a root)"; }
    prune
    write_metrics
    log "done: $ok ok, $fail failed${failed_list:+ (${failed_list# })}"
    if [ "$fail" -gt 0 ]; then
        notify "<b>nix-farm</b> $short: $ok ok, $fail failed —${failed_list} (log: $LOGS)"
    fi
    [ "$SOURCE_LEAK" = 1 ] && notify "<b>nix-farm</b>: decrypted source copy still in /nix/store after $short — check keep-derivations / referrers"
    return 0
}

prune() {
    local d f
    # status files (and roots) of profiles no longer in FARM_PROFILES would keep a stale failed metric alive
    for f in "$STATUS"/*.json; do
        [ -f "$f" ] || continue
        case "$(basename "$f" .json)" in index|candidate) continue ;; esac
        echo " $PROFILES " | grep -q " $(basename "$f" .json) " || rm -f "$f"
    done
    # The current candidate's roots (cand-<id>) are not counted against KEEP for CAND_KEEP_HOURS: three pushes while
    # a candidate waits for a human would otherwise unroot it, nix-gc would delete its outputs and the commit would
    # recompile every profile. Roots of any other candidate go at once.
    local cur; cur=$(python3 -c 'import json,sys,time
try: d=json.load(open(sys.argv[1]))
except Exception: d={}
print(d.get("id","") if time.time()-d.get("started",0) < float(sys.argv[2])*3600 else "")' "$STATUS/candidate/meta.json" "$CAND_KEEP_HOURS" 2>/dev/null || true)
    for d in "$ROOTS"/*/; do
        [ -d "$d" ] || continue
        # newest first by mtime; drop everything past KEEP
        find "$d" -maxdepth 1 -type l ! -name 'cand-*' -printf '%T@ %p\n' 2>/dev/null | sort -rn | awk -v k="$KEEP" 'NR>k {print $2}' | xargs -r rm -f
        find "$d" -maxdepth 1 -type l -name 'cand-*' ! -name "cand-${cur:-none}" -delete 2>/dev/null || true
    done
}

# Rollout record (AINF-637 plan §3.1). A lock on main the record does not describe opens a new one: $1 rev, $2 lock blob
# sha, $3 weekly|human. first_seen = now (the poll sees main's head within a minute); base_out = each ring's last
# farm-built toplevel, the "before" of the n/a rule. No readable record = bootstrap: "done" only when every per-profile
# status file already names this lock (built and deployed before the record existed); otherwise the lock is unproven
# and the record opens "rolling", prev = the status files' lock.
rollout_open() {
    [ -n "$RINGS" ] || return 0
    mkdir -p "$ROLLOUT_DIR"
    local rlock slock pstate rprev rcommit rvst rvc prev boot=0 lastc
    # the current record, untrusted (shas only as 40 hex digits, words only [A-Za-z0-9_-], "-" = none). pstate = whether the
    # lock it describes was proven: its state, or for a revert record the proof state it inherited (a revert is "done" by
    # construction, which says nothing about the lock it went back to).
    read -r rlock slock pstate rprev rcommit rvst rvc < <(python3 - "$ROLLOUT" "$STATUS" <<'PY'
import collections,glob,json,os,sys
h=lambda x: x if isinstance(x,str) and len(x)==40 and all(c in "0123456789abcdef" for c in x) else "-"
w=lambda x: "".join(c for c in str(x or "") if c.isascii() and (c.isalnum() or c in "_-")) or "-"
try: r=json.load(open(sys.argv[1]))
except Exception: r={}
if not isinstance(r,dict): r={}
rv=r.get("revert") if isinstance(r.get("revert"),dict) else {}
ps=r.get("prev_state") if r.get("mode")=="revert" else r.get("state")
locks=[]
for f in glob.glob(os.path.join(sys.argv[2],"*.json")):
    if os.path.basename(f)=="index.json": continue
    try: locks.append(json.load(open(f)).get("lock_sha") or "")
    except Exception: pass
c=collections.Counter(l for l in locks if l)
s=c.most_common(1)[0][0] if c else "-"
print(h(r.get("lock_sha")), s if len(c)==1 and len(locks)==sum(c.values()) else ("~"+s if s!="-" else "-"),
      w(ps), h(r.get("prev_lock_sha")), h(r.get("commit")), w(rv.get("status")), h(rv.get("commit")))
PY
)
    [ "$rlock" = "$2" ] && return 0
    # D2 (phase-7 re-audit): main went back to the record's previous lock through the farm's own revert, but the collector
    # did not record it (the push landed, then the rewrite failed or the run was killed). Record the revert here, never a
    # "human" record for the previous lock: that would drop the bad lock from `reverted` and let its nodes downgrade.
    if [ "$rlock" != - ] && [ "$rprev" = "$2" ]; then
        lastc=$(as_farm git -C "$SRC" log -1 --format=%H "$1" -- flake.lock 2>/dev/null)
        if { [ "$rvst" = pushing ] && [ "$rvc" = "$lastc" ]; } || { [ -n "$lastc" ] && [ "$(as_farm git -C "$SRC" log -1 --format=%an "$lastc")" = nix-farm ] \
             && [[ "$(as_farm git -C "$SRC" log -1 --format=%s "$lastc")" == "flake.lock: automatic revert of ${rlock:0:8} to ${2:0:8} — "* ]]; }; then
            rollout_mark_reverted "$lastc" "$2" "$rlock" "$rcommit" "the poll found it on main" && return 0
        fi
    fi
    [ "$rlock" = - ] && [ "$slock" = "$2" ] && boot=1
    prev=$rlock; [ "$prev" = - ] && prev=${slock#\~}; [ "$prev" = - ] && prev=""
    # the previous lock file, for the revert (phase 7): lock_sha is the committed blob's sha
    if [ -n "$prev" ] && [ "$prev" != "$2" ]; then
        local pt; pt=$(mktemp "$ROLLOUT_DIR/.prev.lock.XXXXXX")
        if as_farm git -C "$SRC" cat-file blob "$prev" > "$pt" 2>/dev/null; then mv "$pt" "$ROLLOUT_DIR/prev.lock"
        else rm -f "$pt"; log "rollout: previous lock ${prev:0:8} not in the checkout — not saved"; fi
    fi
    python3 - "$ROLLOUT" "$STATUS" "$1" "$2" "$3" "$prev" "$RINGS" "$boot" "$([ "$rlock" = - ] || echo "$pstate")" <<'PY'
import json,os,sys,time
def atomic(p,s):
    import tempfile; fd,t=tempfile.mkstemp(dir=os.path.dirname(p) or ".",prefix=".%s." % os.path.basename(p)); os.fchmod(fd,0o644)
    with os.fdopen(fd,"w") as o: o.write(s); o.flush(); os.fsync(o.fileno())
    os.replace(t,p)
f,st,rev,lock,mode,prev,rings,boot,pstate=sys.argv[1:10]; rings=rings.split()
def out(p):
    try: return json.load(open(os.path.join(st,p+".json"))).get("out") or ""
    except Exception: return ""
# prev_state: whether prev was proven ("done") when this record replaced it; a revert to it trusts it only then (D1)
r={"lock_sha":lock,"prev_lock_sha":prev,"prev_state":pstate if pstate!="-" else "","commit":rev,"first_seen":int(time.time()),"mode":mode,"state":"rolling",
   "rings":{p:{"phase":"pending","ts":0} for p in rings},"base_out":{p:out(p) for p in rings},"after_out":{}}
if boot=="1": r.update(state="done",rings={},note="bootstrap: every status file already named this lock when the record started")
atomic(f,json.dumps(r))
print("rollout: %s record for lock %s at %s (%s)" % ("bootstrap" if boot=="1" else "new",lock[:8],rev[:8],mode))
PY
}
# After a build: the first farm-built toplevel of each ring under the record's lock (the "after" of the n/a rule)
rollout_after() { # $1 rev $2 lock
    if [ -z "$RINGS" ] || [ ! -f "$ROLLOUT" ]; then return 0; fi
    python3 - "$ROLLOUT" "$STATUS" "$1" "$2" <<'PY'
import json,os,sys
def atomic(p,s):
    import tempfile; fd,t=tempfile.mkstemp(dir=os.path.dirname(p) or ".",prefix=".%s." % os.path.basename(p)); os.fchmod(fd,0o644)
    with os.fdopen(fd,"w") as o: o.write(s); o.flush(); os.fsync(o.fileno())
    os.replace(t,p)
f,st,rev,lock=sys.argv[1:5]
r=json.load(open(f))
if r.get("lock_sha")!=lock: sys.exit(0)
a=r.setdefault("after_out",{}); ch=False
for p in r.get("base_out") or {}:
    if p in a: continue
    try: d=json.load(open(os.path.join(st,p+".json")))
    except Exception: continue
    if d.get("rev")==rev and d.get("status")=="ok" and d.get("lock_sha")==lock and d.get("out"): a[p]=d["out"]; ch=True
if ch: atomic(f,json.dumps(r))
PY
}
# Collector (nix-farm-rollout.timer, every 2 min; never touches the checkout's worktree or refs — the revert only borrows its
# objects through --reference-if-able): ring phases from the local Prometheus as
# root, accepted only for the record's lock and ts >= first_seen; n/a when a ring's farm-built toplevel did not change with
# the lock; forward-only (a reported deployed/suspect does not undo n/a, failed overrides everything); "done" when every
# gate ring is confirmed or n/a. A failed ring is recorded in would_revert (rings merged as more fail, first ts kept);
# rollout_revert acts on it when nixBuildFarmRevert is on.
# suspect (second pass red, plan §3.4) ranks between deployed and n/a: it holds the gate, heals to confirmed, and never
# undoes n/a (an unchanged toplevel cannot be the lock's fault).
# ts >= first_seen - 600: the node's clock stamps ts, the farm's first_seen. A record that cannot be read is logged and
# left alone (exit 0): a failing collector unit would fail the VPS's own post-deploy check.
# After "done" only the informational rings already in the record move (same rules), nothing else in it; written and
# logged only when a phase moved (before AINF-701 every run logged "lock X done", 720 lines a day).
rollout_collect() {
    [ -n "$RINGS" ] || { log "FARM_ROLLOUT_RINGS empty — no rollout record"; return 0; }
    # after a reboot /run is empty and stays so until the first build (measured on the VPS: boot 19:51, first poll 20:01;
    # under enforce every gate fails closed meanwhile): nix-farm-init republishes at boot, and so does the collector
    [ -f "$ROLLOUT" ] || { log "rollout: no record yet"; if [ ! -e "$RUN_DIR/index.json" ] && [ -f "$STATUS/index.json" ]; then write_index; fi; return 0; }
    local rc=0 out l
    # lines "NOTIFY:<text>" go to Telegram, the rest to the log
    out=$(python3 - "$ROLLOUT" "$PROM_API" "$RINGS" "$GATE_RINGS" "$REVERT" "$ROLLOUT_ALERTS" "$STALL_HOURS" "$INSTANCES" <<'PY'
import json,os,sys,time,urllib.parse,urllib.request
def atomic(p,s):
    import tempfile; fd,t=tempfile.mkstemp(dir=os.path.dirname(p) or ".",prefix=".%s." % os.path.basename(p)); os.fchmod(fd,0o644)
    with os.fdopen(fd,"w") as o: o.write(s); o.flush(); os.fsync(o.fileno())
    os.replace(t,p)
f,api,rings,gate,revert,alerts,stall_h,insts=sys.argv[1:9]; rings=rings.split(); gate=[p for p in gate.split() if p in rings] or rings
inst=dict(x.split("=",1) for x in insts.split() if "=" in x)
# AINF-706: a series counts for ring p only when it was scraped from p's own node_exporter (see INSTANCES in the shell)
def own(p,m):
    i=inst.get(p)
    return bool(i) and m.get("instance")==i and m.get("job")==i+"_node"
def query(q,suffix):
    if api.startswith("file:"): return json.load(open(api[5:]+suffix))
    return json.load(urllib.request.urlopen(api+"/api/v1/query?"+urllib.parse.urlencode({"query":q}),timeout=15))
try:
    r=json.load(open(f)); lock=r["lock_sha"]
except Exception as e:
    print("rollout: record %s unreadable (%s) — left alone" % (f,str(e).replace("\n"," "))); sys.exit(3)
now=int(time.time())
# Every value printed below that comes from the record (the farm user's tree) or from a Prometheus label goes through
# these first: the shell loop turns a stdout line "NOTIFY:<text>" into Telegram, so a "\nNOTIFY:" inside a phase, a lock
# or a ring name must not reach stdout. Phases only from rank, shas only as 40 hex digits, rings only from the config.
rank={"pending":0,"blocked":1,"deployed":2,"suspect":3,"n/a":4,"confirmed":5,"failed":6}
sp=lambda x: x if isinstance(x,str) and x in rank else "?"
hx=lambda x: x if isinstance(x,str) and len(x)==40 and all(c in "0123456789abcdef" for c in x) else "?"
L=hx(lock)[:8]; md=r.get("mode") if r.get("mode") in ("weekly","human","revert") else "?"
old_rings=r.get("rings") if isinstance(r.get("rings"),dict) else {}
# a ring entry without a usable phase ({} included) counts as pending: judge() must always get a dict with a str phase
def cur(p):
    o=old_rings.get(p)
    return o if isinstance(o,dict) and isinstance(o.get("phase"),str) and o["phase"] else {"phase":"pending","ts":0}
done=r.get("state")=="done"
if done:
    # AINF-701: "done" is final for the gate rings, but the informational ones deploy later (DESK_A Sat, laptops Sun/Mon;
    # measured 12-12..14: d426425f done Sat 12:42, DESK_A deployed it Sat 19:29, YOGA Mon 09:00, record said pending).
    # Only rings the record already lists (a bootstrap or revert record has rings {} on purpose) and that neither the
    # config nor the record calls gate rings. state, would_revert, revert, stalled and Telegram are never touched here;
    # written only when a phase moved, silent otherwise (no Prometheus query either when there is nothing to follow).
    rg=r.get("gate_rings") if isinstance(r.get("gate_rings"),list) else []
    info=[p for p in rings if p not in gate and p not in rg and p in old_rings]
    if not info: sys.exit(0)
fs=float(r.get("first_seen") or 0)
try:
    res=query("last_over_time(nixos_autodeploy_lock_phase[8d])","")["data"]["result"]
except Exception as e:
    if done: sys.exit(0)   # informational rings only: not worth a line every 2 min while Prometheus is down
    res=[]; print("rollout: Prometheus query failed (%s) — reported phases kept" % str(e).replace("\n"," "))
# one second can hold two phases of a ring (deployed and failed in one run): the higher rank wins a tie
seen={}
for s in res:
    m=s.get("metric") or {}; p=m.get("profile")
    if m.get("lock")!=lock or p not in rings or not own(p,m): continue
    try: ts=float(s["value"][1])
    except Exception: continue
    if ts<fs-600: continue
    ph=m.get("phase") or "?"
    if p not in seen or ts>seen[p][1] or (ts==seen[p][1] and rank.get(ph,0)>rank.get(seen[p][0],0)): seen[p]=(ph,ts)
base=r.get("base_out") if isinstance(r.get("base_out"),dict) else {}; after=r.get("after_out") if isinstance(r.get("after_out"),dict) else {}
def judge(p,old):
    c={"phase":"pending","ts":0}
    if p in seen: c={"phase":seen[p][0],"ts":int(seen[p][1])}
    if base.get(p) and base.get(p)==after.get(p) and rank.get(c["phase"],0)<rank["n/a"]: c={"phase":"n/a","ts":0}
    return c if rank.get(c["phase"],0)>rank.get(old.get("phase"),0) else old
if done:
    ch=False
    for p in info:
        old=cur(p); c=judge(p,old)
        if c is old: continue
        old_rings[p]=c; ch=True
        print("rollout: %s %s -> %s for lock %s (informational ring, record done: recorded only)" % (p,sp(old["phase"]),sp(c["phase"]),L))
    if ch: r["rings"]=old_rings; atomic(f,json.dumps(r))
    sys.exit(0)
new={}
for p in rings:
    old=cur(p)
    new[p]=judge(p,old)
    if new[p]["phase"]!=old["phase"]: print("rollout: %s %s -> %s for lock %s" % (p,sp(old["phase"]),sp(new[p]["phase"]),L))
bad=[p for p in rings if new[p]["phase"]=="failed"]
wr=r.get("would_revert") if isinstance(r.get("would_revert"),dict) else None
added=[p for p in bad if p not in ((wr or {}).get("rings") or [])]
if added:
    # a ring failing later joins the first one (a laptop forced past the gate may fail before the NAS); the first ts stays
    if wr: wr["rings"]=list(wr.get("rings") or [])+added
    else: r["would_revert"]={"rings":added,"ts":now,"to":r.get("prev_lock_sha","")}
    print("rollout: WOULD REVERT lock %s to %s (%s failed) — %s" % (L,hx(r.get("prev_lock_sha"))[:8]," ".join(p if p in rings else "?" for p in r["would_revert"]["rings"]),
          "revert follows" if revert=="1" else "recorded only (nixBuildFarmRevert off)"))
r["rings"]=new; r["collected"]=now; r["gate_rings"]=gate
miss=[p for p in gate if new[p]["phase"] not in ("confirmed","n/a")]
if not miss:
    r["state"]="done"; r.pop("stalled",None); print("rollout: lock %s done (%s)" % (L," ".join(gate)))
    if alerts=="1": print("NOTIFY:<b>nix-farm</b>: lock %s (%s) proven — %s; rollout done after %.0f h" % (L,md,", ".join("%s %s" % (p,sp(new[p]["phase"])) for p in gate),(now-fs)/3600))
elif now-fs>=float(stall_h)*3600:
    # whether a missing ring's node carries a rollback cooldown stamp (no profile label on that gauge: joined through the
    # lock-phase series of the same instance and job; a node that never reported a phase is simply not named). AINF-706:
    # only the ring's own scrape, or a forged profile label on another host would lend it that host's cooldown
    cd={}
    try:
        for s in query("max by (profile, instance, job) (last_over_time(nixos_autodeploy_lock_phase[8d]) * 0 + on(instance, job) group_left nixos_autodeploy_cooldown)",".cooldown")["data"]["result"]:
            m=s.get("metric") or {}; p=m.get("profile")
            if p in rings and own(p,m) and float(s["value"][1])>0: cd[p]=True
    except Exception: cd={}
    r["stalled"]={"since":int(fs),"hours":int((now-fs)/3600),"missing":{p:new[p]["phase"] for p in miss},"cooldown":[p for p in miss if cd.get(p)]}
    # logged once per record whatever the alerts flag (the collector runs every 2 min); the Telegram line once, with alerts on
    if not r.get("stalled_logged"):
        r["stalled_logged"]=now; print("rollout: lock %s still rolling after %d h, waiting on %s" % (L,(now-fs)/3600," ".join(miss)))
    if not r.get("stalled_alerted"):
        if alerts=="1":
            r["stalled_alerted"]=now
            print("NOTIFY:<b>nix-farm</b>: lock %s (%s) still rolling after %d h — waiting on %s. The next rings wait (they never proceed on a timeout)." % (L,md,(now-fs)/3600,
                  ", ".join("%s %s%s" % (p,sp(new[p]["phase"])," (cooldown stamp: its last deploy was rolled back, a human must look)" if cd.get(p) else "") for p in miss)))
atomic(f,json.dumps(r))
PY
) || rc=$?
    while IFS= read -r l; do case "$l" in NOTIFY:*) notify "${l#NOTIFY:}" ;; ?*) echo "$l" ;; esac; done <<<"$out"
    # one Telegram line per corrupt spell (stamp cleared once the record reads again); any other collector error is logged:
    # the unit must not fail (it would fail the VPS's own post-deploy check)
    if [ "$rc" = 3 ]; then
        [ -e "$ROLLOUT_DIR/corrupt.alerted" ] || { notify "<b>nix-farm</b>: rollout record $ROLLOUT unreadable — left alone, check it by hand"; touch "$ROLLOUT_DIR/corrupt.alerted"; }
    else
        rm -f "$ROLLOUT_DIR/corrupt.alerted"
        if [ "$rc" = 0 ]; then rollout_revert; else log "rollout: collector failed ($rc) — record unchanged"; fi
    fi
    write_index
}

# Automatic revert (plan §3.2, nixBuildFarmRevert; runs inside the collector, under the rollout lock). Only the bot's own
# weekly lock is reverted, and only for a failed gate ring: a lock a human committed (mode human, including lock-rollout's
# push) is never touched, nor a record whose main lock or last flake.lock commit is no longer the bot's (a human committed
# after it). Never twice: a refused or done revert is final for the record, a failed push is retried every
# REVERT_RETRY_SECS up to REVERT_MAX_TRIES. The commit is built in a scratch bare clone (never $SRC: a build may hold it)
# from main's tree with flake.lock = the saved previous lock, so it changes flake.lock alone (Gitea's branch protection
# lets the nix-farm user push nothing else). Nodes that already run the reverted lock keep it: the gate holds a revert
# record for them (plan §3.3); the ones still on the previous lock see no lock change. A reverted lock is listed in
# $ROLLOUT_DIR/reverted; weekly never commits it again.
# $1 = a constant python dict expression merged into the record's top level (r = the record, now = time, a = $2…). Every
# value that comes from outside the script goes in through a[i], never into the source: the record lives in a tree the farm
# user owns, so its contents are not trusted by the root collector.
rollout_patch() {
    python3 - "$ROLLOUT" "$@" <<'PY'
import json,os,sys,time,tempfile
f=sys.argv[1]; a=sys.argv[3:]; r=json.load(open(f)); now=int(time.time()); r.update(eval(sys.argv[2]))
fd,t=tempfile.mkstemp(dir=os.path.dirname(f),prefix=".rollout.json."); os.fchmod(fd,0o644)
with os.fdopen(fd,"w") as o: o.write(json.dumps(r)); o.flush(); os.fsync(o.fileno())
os.replace(t,f)
PY
}
# The record's fields for the shell, untrusted (see rollout_patch): shas only as 40 hex digits, numbers only as integers,
# names only after [^A-Za-z0-9_-] → "?" (they are shown in messages, never evaluated); "-" = empty. Fields: state mode lock
# prev commit rings gate-rings revert-status revert-n revert-ts; nothing when no ring failed.
REVERT_FIELDS_PY='
import json,sys
r=json.load(open(sys.argv[1])); rv=r.get("would_revert")
if not isinstance(rv,dict) or not isinstance(rv.get("rings"),list): sys.exit(0)
h=lambda x: x if isinstance(x,str) and len(x)==40 and all(c in "0123456789abcdef" for c in x) else ""
w=lambda x: "".join(c if c.isascii() and (c.isalnum() or c in "_-") else "?" for c in str(x or ""))
i=lambda x: str(x) if isinstance(x,int) and not isinstance(x,bool) else "0"
gate=r.get("gate_rings") if isinstance(r.get("gate_rings"),list) else rv["rings"]
rev=r.get("revert") if isinstance(r.get("revert"),dict) else {}
f=(w(r.get("state")),w(r.get("mode")),h(r.get("lock_sha")),h(r.get("prev_lock_sha")),h(r.get("commit")),",".join(w(p) for p in rv["rings"]),
   ",".join(w(p) for p in rv["rings"] if p in gate),w(rev.get("status")),i(rev.get("n")),i(rev.get("ts")))
print(" ".join(x or "-" for x in f))
'
# The record of a revert that is on main: $1 revert commit, $2 the lock main went back to, $3 the reverted lock, $4 the bot's
# commit, $5 why (message). The ring names are copied from the record by python itself (literal, never through the shell or
# the source); prev_state (was $2 proven?) carries over from the reverted record, the gate trusts the revert only if "done".
rollout_mark_reverted() {
    rollout_patch "{'lock_sha':a[0],'prev_lock_sha':a[1],'commit':a[2],'first_seen':now,'mode':'revert','state':'done','prev_state':r.get('prev_state') or '','rings':{},'base_out':{},'after_out':{},'would_revert':None,'stalled':None,'revert':{'status':'done','commit':a[2],'ts':now},'reverted':{'lock':a[1],'commit':a[3],'rings':list((r.get('would_revert') if isinstance(r.get('would_revert'),dict) else {}).get('rings') or []),'ts':now}}" "$2" "$3" "$1" "$4" || return 1
    grep -qs "^$3 " "$ROLLOUT_DIR/reverted" || echo "$3 $(date +%s)" >> "$ROLLOUT_DIR/reverted"
    log "rollout: lock ${3:0:8} REVERTED to ${2:0:8} on $BRANCH (${1:0:8}) — $5"
    notify "<b>nix-farm</b>: lock ${3:0:8} REVERTED to ${2:0:8} on main (${1:0:8}) — $5. Nodes on ${3:0:8} keep it until the next bump (sudo dotfiles-deploy-now --accept-lock ${2:0:12} takes one back); the rest see no lock change."
}
rollout_revert() {
    [ "$REVERT" = 1 ] || return 0
    local st mode lock prev commit rings grings rst rn rts now why res
    read -r st mode lock prev commit rings grings rst rn rts < <(python3 -c "$REVERT_FIELDS_PY" "$ROLLOUT" 2>/dev/null) || return 0
    [ -n "${st:-}" ] && [ "$st" = rolling ] || return 0
    case "$rst" in done|refused|gaveup|invalid) return 0 ;; esac
    if [ "$lock" = - ] || [ "$commit" = - ]; then
        rollout_patch "{'revert':{'status':'invalid','ts':now}}" || true
        notify "<b>nix-farm</b>: the rollout record's lock or commit is not a valid sha — no automatic revert, check $ROLLOUT"
        return 0
    fi
    now=$(date +%s)
    [ "$rst" = failed ] && [ $((now - rts)) -lt "$REVERT_RETRY_SECS" ] && return 0
    # only informational rings failed: not final, said once; a gate ring failing later is judged then
    if [ "$grings" = - ]; then
        [ "$rst" = informational ] && return 0
        rollout_patch "{'revert':{'status':'informational','ts':now}}" || return 0
        log "rollout: lock ${lock:0:8}: only informational rings failed ($rings) — no revert unless a gate ring fails"
        notify "<b>nix-farm</b>: lock ${lock:0:8} failed on $rings only (rings that do not gate the rollout) — not reverted; a gate ring failing later would revert it."
        return 0
    fi
    why=""
    if [ "$mode" != weekly ]; then why="it was committed by a human (record mode $mode), only the weekly bot's lock is reverted automatically"
    elif python3 -c 'import json,sys,time
d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("source")=="manual" and d.get("lock_sha")==sys.argv[2] and time.time()-d.get("started",0)<float(sys.argv[3])*3600 else 1)' "$STATUS/candidate/meta.json" "$lock" "$CAND_KEEP_HOURS" 2>/dev/null
    then why="it is also the lock of a lock-rollout candidate (a forced rollout a human drives)"
    elif [ "$prev" = - ] || [ ! -s "$ROLLOUT_DIR/prev.lock" ] || [ "$(git hash-object "$ROLLOUT_DIR/prev.lock" 2>/dev/null)" != "$prev" ]; then why="the saved previous lock is missing or is not ${prev:0:8}"
    elif grep -qs "^$prev " "$ROLLOUT_DIR/reverted"; then why="the previous lock ${prev:0:8} was itself reverted once"
    fi
    if [ -z "$why" ]; then
        local tmp; tmp=$(as_farm mktemp -d "$HOME_DIR/.revert.XXXXXX") || tmp=""
        if [ -n "$tmp" ]; then res=$(revert_in "$tmp" "$lock" "$prev" "$commit" "ring(s) ${grings//,/ } failed (AINF-637)"); rm -rf "$tmp"; else res="failed cannot create a scratch dir in $HOME_DIR"; fi
        case "$res" in refused\ *) why=${res#refused } ;; esac
    fi
    if [ -n "$why" ]; then
        rollout_patch "{'revert':{'status':'refused','reason':a[0],'ts':now}}" "$why" || return 0
        log "rollout: NOT reverting lock ${lock:0:8} — $why"
        notify "<b>nix-farm</b>: lock ${lock:0:8} failed on $rings but is NOT reverted automatically: $why. The next rings wait; take it back by hand if needed."
        return 0
    fi
    case "$res" in
        ok\ *)
            rollout_mark_reverted "${res#ok }" "$prev" "$lock" "$commit" "ring(s) $grings failed" \
                || { log "rollout: revert ${res#ok } pushed but the record could not be rewritten — the next run or poll finds it on main"; notify "<b>nix-farm</b>: lock ${lock:0:8} reverted on main (${res:3:8}) but the rollout record could not be rewritten — retried next run"; } ;;
        *)
            local n=$((rn + 1)) s=failed; [ "$n" -ge "$REVERT_MAX_TRIES" ] && s=gaveup
            rollout_patch "{'revert':{'status':a[0],'reason':a[1],'n':int(a[2]),'ts':now}}" "$s" "${res#failed }" "$n" || true   # n from before the pushing mark
            log "rollout: revert of ${lock:0:8} failed ($n/$REVERT_MAX_TRIES): ${res#failed }"
            if [ "$n" = 1 ]; then notify "<b>nix-farm</b>: revert of lock ${lock:0:8} FAILED: ${res#failed } — retried every $((REVERT_RETRY_SECS / 60)) min"
            elif [ "$s" = gaveup ]; then notify "<b>nix-farm</b>: revert of lock ${lock:0:8} given up after $n tries: ${res#failed } — the next rings wait; revert by hand"; fi ;;
    esac
}
# Manual revert (AINF-705, plan §3.4): `sudo nix-farm rollout revert <LOCK>` on the VPS, for a lock the automatic path will
# not take back (a suspect ring holding the next ones, a human's lock, nixBuildFarmRevert off). <LOCK> = at least 8 hex
# digits of the record's lock (the human names what he reverts; a record that moved meanwhile is refused). Same commit,
# record, `reverted` list and Telegram line as the automatic one, under the rollout lock. Refused: a revert record, a lock
# that is no longer main's or a later flake.lock commit on main (revert_in), a missing/mismatched prev.lock, a previous
# lock that was itself reverted. Not gated on nixBuildFarmRevert, the lock-rollout candidate or the ring phases: a human
# decided. Exit 0 = reverted (or already on main), 1 = refused/failed (said on stdout and in the log).
rollout_manual_revert() {
    local want=$1 st mode lock prev commit why res tmp
    read -r st mode lock prev commit < <(python3 -c '
import json,sys
try: r=json.load(open(sys.argv[1]))
except Exception: r={}
if not isinstance(r,dict): r={}
h=lambda x: x if isinstance(x,str) and len(x)==40 and all(c in "0123456789abcdef" for c in x) else "-"
w=lambda x: "".join(c for c in str(x or "") if c.isascii() and (c.isalnum() or c in "_-")) or "-"
print(w(r.get("state")),w(r.get("mode")),h(r.get("lock_sha")),h(r.get("prev_lock_sha")),h(r.get("commit")))' "$ROLLOUT" 2>/dev/null) || true
    why=""
    if ! [[ "$want" =~ ^[0-9a-f]{8,40}$ ]]; then why="name the lock to revert: nix-farm rollout revert <at least 8 hex digits of the record's lock_sha>"
    elif [ "${lock:--}" = - ] || [ "${commit:--}" = - ]; then why="no readable rollout record with a valid lock and commit ($ROLLOUT)"
    elif [ "${lock:0:${#want}}" != "$want" ]; then why="the record's lock is ${lock:0:8}, not $want"
    elif [ "$mode" = revert ]; then why="the record is already a revert (main went back to ${lock:0:8}); reverting it would put the bad lock back"
    elif [ "$prev" = - ] || [ ! -s "$ROLLOUT_DIR/prev.lock" ] || [ "$(git hash-object "$ROLLOUT_DIR/prev.lock" 2>/dev/null)" != "$prev" ]; then why="the saved previous lock is missing or is not ${prev:0:8}"
    elif grep -qs "^$prev " "$ROLLOUT_DIR/reverted"; then why="the previous lock ${prev:0:8} was itself reverted once"
    fi
    if [ -z "$why" ]; then
        tmp=$(as_farm mktemp -d "$HOME_DIR/.revert.XXXXXX") || tmp=""
        if [ -n "$tmp" ]; then res=$(revert_in "$tmp" "$lock" "$prev" "$commit" "manual revert, nix-farm rollout revert (AINF-705)" resolve); rm -rf "$tmp"; else res="failed cannot create a scratch dir in $HOME_DIR"; fi
        case "$res" in
            ok\ *) rollout_mark_reverted "${res#ok }" "$prev" "$lock" "$commit" "manual revert (nix-farm rollout revert, record was $st)" \
                     || { log "rollout: manual revert ${res:3:8} pushed but the record could not be rewritten — the next poll finds it on main"; return 1; }
                 write_index; return 0 ;;
            *) why=${res#refused }; why=${why#failed } ;;
        esac
    fi
    log "rollout: manual revert of ${want:-?} NOT done — $why"
    return 1
}
# $1 scratch dir (farm user's), $2 lock, $3 prev, $4 the record's commit, $5 the subject's tail (why), $6 "resolve" = $4 is the
# head the poll built, not necessarily the flake.lock commit → "ok COMMIT" | "refused WHY" | "failed WHY"
# resolve (manual path only, Opus audit of AINF-705): a human record's commit is the head the poll built (rollout_open
# "commit":rev), so a lock commit followed by another commit or a merge before the poll (26.11: record at merge 4fb83290,
# lock commit 28c9e195) never equals main's last flake.lock commit and every manual revert was refused. The automatic path
# keeps the exact check: its record commit is the bot's own lock commit.
# Every network step is bounded (timeout + ssh keepalives): worst case clone 2T + 3 × (push T + fetch T) = 8T (T = 120 s:
# 16 min), under the collector unit's TimeoutStartSec (nix-build-farm.nix). A push that reached Gitea but whose answer was
# lost, or a run that died before rewriting the record, is recognised on the next look: main's lock is prev and its last
# flake.lock commit is nix-farm's automatic revert of this lock → "ok <that commit>", so the record and `reverted` follow.
REVERT_GIT_TIMEOUT=${FARM_REVERT_GIT_TIMEOUT:-120}
revert_in() {
    local d=$1 lock=$2 prev=$3 commit=$4 why=$5 resolve=${6:-} head cur last blob fm tree c ka="-o ServerAliveInterval=15 -o ServerAliveCountMax=4"
    local rd="$GIT_SSH_COMMAND $ka" wr="ssh -i $PUSH_KEY -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 $ka"
    # the manual revert (AINF-705) keeps this subject: rollout_open recognises a revert on main by it (D2)
    local subj="flake.lock: automatic revert of ${lock:0:8} to ${prev:0:8}"
    # objects from the farm checkout when it has them (no full transfer); never its worktree or refs
    GIT_SSH_COMMAND=$rd as_farm timeout "$((REVERT_GIT_TIMEOUT * 2))" git clone -q --bare --single-branch --branch "$BRANCH" --reference-if-able "$SRC" "$REPO" "$d" 2>>"$LOGS/revert.log" \
        || { echo "failed clone of $REPO (log: $LOGS/revert.log)"; return; }
    if [ "$resolve" = resolve ]; then
        local rc; rc=$(as_farm git -C "$d" log -1 --format=%H "$commit" -- flake.lock 2>/dev/null) || rc=""
        [ -n "$rc" ] && [ "$(as_farm git -C "$d" rev-parse "$rc:flake.lock" 2>/dev/null)" = "$lock" ] \
            || { echo "refused the record's commit ${commit:0:8} is not on $BRANCH or its last flake.lock commit does not carry ${lock:0:8}"; return; }
        commit=$rc
    fi
    for _ in 1 2 3; do
        head=$(as_farm git -C "$d" rev-parse "refs/heads/$BRANCH") || { echo "failed no $BRANCH in the clone"; return; }
        cur=$(as_farm git -C "$d" rev-parse "$head:flake.lock")
        last=$(as_farm git -C "$d" log -1 --format=%H "$head" -- flake.lock)
        if [ "$cur" = "$prev" ] && [ "$(as_farm git -C "$d" log -1 --format=%an "$last")" = nix-farm ] \
           && [ "$(as_farm git -C "$d" rev-parse "$last^:flake.lock" 2>/dev/null)" = "$lock" ] \
           && [[ "$(as_farm git -C "$d" log -1 --format=%s "$last")" == "$subj — "* ]]; then
            echo "ok $last"; return   # our own revert is already on main
        fi
        [ "$cur" = "$lock" ] || { echo "refused main's flake.lock is ${cur:0:8} now, not ${lock:0:8} (a human moved it)"; return; }
        [ "$last" = "$commit" ] || { echo "refused the last flake.lock commit on main is ${last:0:8}, not the record's ${commit:0:8} (a human committed after it)"; return; }
        blob=$(as_farm git -C "$d" hash-object -w --stdin < "$ROLLOUT_DIR/prev.lock")
        [ "$blob" = "$prev" ] || { echo "refused the saved previous lock hashes to ${blob:0:8}, not ${prev:0:8}"; return; }
        fm=$(as_farm git -C "$d" ls-tree "$head" flake.lock | cut -d' ' -f1)
        if ! { as_farm env GIT_INDEX_FILE="$d/revert.index" git -C "$d" read-tree "$head" \
               && as_farm env GIT_INDEX_FILE="$d/revert.index" git -C "$d" update-index --cacheinfo "${fm:-100644},$blob,flake.lock" \
               && tree=$(as_farm env GIT_INDEX_FILE="$d/revert.index" git -C "$d" write-tree) \
               && c=$(as_farm git -C "$d" -c user.name=nix-farm -c user.email=nix-farm@vps-prod.local commit-tree "$tree" -p "$head" \
                      -m "$subj — $why"); }; then
            echo "failed building the revert commit"; return
        fi
        # before the push: a run that dies after it leaves the poll (rollout_open) a record that says which commit to look for
        rollout_patch "{'revert':{'status':'pushing','commit':a[0],'n':(r.get('revert') if isinstance(r.get('revert'),dict) else {}).get('n',0),'ts':now}}" "$c" || { echo "failed the record cannot be marked before the push"; return; }
        if GIT_SSH_COMMAND=$wr as_farm timeout "$REVERT_GIT_TIMEOUT" git -C "$d" push -q origin "$c:refs/heads/$BRANCH" 2>>"$LOGS/revert.log"; then echo "ok $c"; return; fi
        # main moved meanwhile, or the push landed and its answer was lost: fetch and judge again (the check above finds our own
        # revert; a human lock commit becomes a refusal)
        GIT_SSH_COMMAND=$rd as_farm timeout "$REVERT_GIT_TIMEOUT" git -C "$d" fetch -q origin "+refs/heads/$BRANCH:refs/heads/$BRANCH" 2>>"$LOGS/revert.log" || true
    done
    echo "failed push rejected 3x (log: $LOGS/revert.log)"
}

# Phase 2: weekly lock bump. Builds first, commits only when every profile is green; the bot is a
# Write collaborator outside the push whitelist, so Gitea itself rejects anything but flake.lock.
weekly() {
    [ -n "$UPDATE_INPUTS" ] || { log "FARM_UPDATE_INPUTS empty — nothing to bump"; return 2; }
    # D1 (phase-7 re-audit): never bump over a lock that is still rolling — a revert of the new one would go back to a lock
    # nobody proved. A stalled rollout is a human's to resolve (the 48 h alert says so); the candidate path is not affected.
    if [ "$COMMIT" = 1 ] && [ "$MANUAL" != 1 ] && [ -n "$RINGS" ] \
       && [ "$(python3 -c 'import json,sys;r=json.load(open(sys.argv[1]));print(r.get("state") if isinstance(r,dict) else "")' "$ROLLOUT" 2>/dev/null)" = rolling ]; then
        local rl; rl=$(python3 -c 'import json,sys;print(str(json.load(open(sys.argv[1])).get("lock_sha"))[:8])' "$ROLLOUT" 2>/dev/null)
        log "weekly: the rollout record (lock $rl) is still rolling — no bump this week"
        # told every week, alerts or not: with the stall alert off this skip would otherwise stop the bumps silently
        notify "<b>nix-farm</b>: weekly lock bump skipped — lock $rl is still rolling (a ring has not confirmed it). The bumps wait for a human: lock-rollout or a lock commit replaces the record."
        return 0
    fi
    # serialised with the poll by farm_lock (systemd Conflicts= would let the poll timer kill us instead)
    ensure_checkout
    as_farm git -C "$SRC" fetch -q origin "$BRANCH"
    as_farm git -C "$SRC" rebase --abort 2>/dev/null || true
    as_farm git -C "$SRC" checkout -q -f --detach "origin/$BRANCH"
    local base; base=$(as_farm git -C "$SRC" rev-parse HEAD)
    local before; before=$(as_farm git -C "$SRC" hash-object flake.lock)
    log "weekly: nix flake update $UPDATE_INPUTS on $(echo "$base" | cut -c1-8)"
    # shellcheck disable=SC2086
    if ! as_farm nix flake update --flake "$SRC" $UPDATE_INPUTS >"$LOGS/weekly-update.log" 2>&1; then
        notify "<b>$WK</b>: nix flake update failed (log: $LOGS/weekly-update.log)"; return 1
    fi
    local after; after=$(as_farm git -C "$SRC" hash-object flake.lock)
    if [ "$before" = "$after" ]; then
        log "weekly: lock unchanged"
        # 3 tells nix-farm-candidate-now (lock-rollout) that there is nothing to roll out; the human reads it there
        [ "$MANUAL" = 1 ] && return 3
        notify "<b>$WK</b>: lock unchanged on $(echo "$base" | cut -c1-8)"; return 0
    fi
    # a lock the collector reverted (nixBuildFarmRevert) is never committed again: a week without upstream movement would
    # otherwise put the same broken lock back on main
    if [ "$COMMIT" = 1 ] && [ "$MANUAL" != 1 ] && grep -qs "^$after " "$ROLLOUT_DIR/reverted"; then
        as_farm git -C "$SRC" checkout -q -- flake.lock
        notify "<b>$WK</b>: the bumped lock ${after:0:8} is one that was reverted earlier — not built, not committed; next week's bump will differ"
        return 0
    fi
    local summary; summary=$(as_farm git -C "$SRC" diff --stat -- flake.lock | tail -1)
    local t0; t0=$(date +%s)
    BUILD_FAILED=0
    # A fresh candidate: results of an older one must not read as this one's (they are told apart by the id, and
    # the directory starts empty). The lock itself is kept so a workstation can deploy exactly what was built.
    CAND_ID="${after:0:8}-$t0"; CAND_BASE=$base
    if ! { as_farm mkdir -p "$STATUS/candidate" && as_farm find "$STATUS/candidate" -maxdepth 1 -name '*.json' -delete \
           && as_farm cp "$SRC/flake.lock" "$STATUS/candidate/flake.lock" \
           && printf '{"id":"%s","lock_sha":"%s","base":"%s","started":%s,"source":"%s","inputs":"%s","requested":"%s"}\n' "$CAND_ID" "$after" "$base" "$t0" "$([ "$MANUAL" = 1 ] && echo manual || echo weekly)" "$UPDATE_INPUTS" "$([ "$MANUAL" = 1 ] && echo "${FARM_CANDIDATE_INPUTS:-}")" | as_farm tee "$STATUS/candidate/meta.json" >/dev/null; }; then
        as_farm git -C "$SRC" checkout -q -- flake.lock; notify "<b>$WK</b>: cannot write $STATUS/candidate — no candidate this week"; return 1
    fi
    build_rev worktree || { as_farm git -C "$SRC" checkout -q -- flake.lock; notify "<b>$WK</b>: build skipped (disk/io guard)"; return 1; }
    local mins=$(( ($(date +%s) - t0) / 60 ))
    if [ "${BUILD_FAILED:-0}" -ne 0 ]; then
        as_farm git -C "$SRC" checkout -q -- flake.lock
        notify "<b>$WK</b>: candidate lock NOT committed — $BUILD_FAILED profile(s) failed in ${mins} min (logs: $LOGS)"
        return 1
    fi
    if [ "$COMMIT" != 1 ]; then
        as_farm git -C "$SRC" checkout -q -- flake.lock
        log "weekly: candidate builds green (${mins} min) but FARM_COMMIT=0 — not committed"
        [ "$MANUAL" = 1 ] && { log "candidate ${CAND_ID} for lock-rollout: lock $after"; return 0; }
        notify "<b>$WK</b> (observation): candidate lock builds green for every profile in ${mins} min; commit disabled"
        return 0
    fi
    local n; n=$(echo "$PROFILES" | wc -w)
    as_farm git -C "$SRC" -c user.name=nix-farm -c user.email=nix-farm@vps-prod.local \
        commit -q -m "flake.lock: weekly bump $(date +%F) — farm $n/$n ok in ${mins} min ($summary)" -- flake.lock
    local attempt pushed=0
    for attempt in 1 2 3; do
        log "weekly: push attempt $attempt"
        if GIT_SSH_COMMAND="ssh -i $PUSH_KEY -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10" \
           as_farm git -C "$SRC" push -q origin "HEAD:refs/heads/$BRANCH" 2>"$LOGS/weekly-push.log"; then pushed=1; break; fi
        as_farm git -C "$SRC" fetch -q origin "$BRANCH"
        # main against the base the candidate was built on — not against HEAD: HEAD carries the bot's own lock
        # commit, so that diff was never empty and every rejected push read as "a human changed the lock" (the
        # rebase below was unreachable; found by scripts/tests/nix-farm-test.sh `rebase`, AINF-637). flake.nix too:
        # changed inputs make the candidate lock a lock for another flake.
        if [ -n "$(as_farm git -C "$SRC" diff --name-only "$base" "origin/$BRANCH" -- flake.lock flake.nix)" ]; then
            notify "<b>$WK</b>: a human changed flake.lock or flake.nix on main during the build — bot aborts, human wins"
            as_farm git -C "$SRC" checkout -q --detach "origin/$BRANCH"; return 1
        fi
        # main was rewritten (force push) rather than extended: a plain rebase would replay the commits a human
        # just removed from main and push them back (measured). Not ours to resolve.
        if ! as_farm git -C "$SRC" merge-base --is-ancestor "$base" "origin/$BRANCH"; then
            notify "<b>$WK</b>: main was rewritten during the build — bot aborts, human wins"
            as_farm git -C "$SRC" checkout -q -f --detach "origin/$BRANCH"; return 1
        fi
        # --onto … HEAD~1: replay the lock commit alone. Identity passed explicitly: the farm user has no git
        # config, and a rebase re-commits.
        as_farm git -C "$SRC" -c user.name=nix-farm -c user.email=nix-farm@vps-prod.local rebase -q --onto "origin/$BRANCH" HEAD~1 || { as_farm git -C "$SRC" rebase --abort; break; }
        base=$(as_farm git -C "$SRC" rev-parse "origin/$BRANCH")
        sleep 60
    done
    if [ "$pushed" != 1 ]; then
        notify "<b>$WK</b>: push rejected 3x (log: $LOGS/weekly-push.log) — lock built but not on main"
        as_farm git -C "$SRC" checkout -q --detach "origin/$BRANCH"; return 1
    fi
    local new; new=$(as_farm git -C "$SRC" rev-parse HEAD)
    log "weekly: committed $(echo "$new" | cut -c1-8) and pushed to $BRANCH"
    # the record first (plan §3.2): build_rev below then sees its lock and does not open a "human" one
    with_rollout_lock "$ROLLOUT_LOCK_WAIT" rollout_open "$new" "$after" weekly || log "rollout: record not opened for ${after:0:8}"
    # Build the pushed commit like any other head, so the per-profile status (what autoSystemDeploy and waybar
    # read) carries its rev and lock. Writing last_rev by hand here made the poll skip the commit for ever while
    # the status kept the old rev: every node waited 40 min for the farm and skipped (AINF-637; reproduced in
    # scripts/tests/nix-farm-test.sh). After a rebase-then-push this tree was never built at all. A build the
    # disk/io guard refuses is not fatal: last_rev is untouched, so the poll builds it.
    BUILD_FAILED=0
    if ! build_rev "$new"; then
        log "weekly: build of the pushed commit refused by a guard or a failed fetch — the poll will build it"
        notify "<b>$WK</b>: flake.lock $(date +%F) committed $(echo "$new" | cut -c1-8) ($summary); its build was refused by the disk/io guard or a failed fetch, the poll will build it before nodes deploy."
        return 0
    fi
    if [ "${BUILD_FAILED:-0}" -ne 0 ]; then
        notify "<b>$WK</b>: flake.lock $(date +%F) committed $(echo "$new" | cut -c1-8) but $BUILD_FAILED profile(s) FAILED on the pushed tree (main moved during the build) — those nodes will not deploy it (logs: $LOGS)"
        return 1
    fi
    notify "<b>$WK</b>: flake.lock $(date +%F) committed $(echo "$new" | cut -c1-8): all profiles ok in ${mins} min ($summary). Nodes deploy from the cache."
}

poll() {
    # `|| rev=""`: with pipefail a refused ls-remote (Gitea restarting during a VPS switch) made the poll exit 128 and
    # fail its unit, which turned that switch's exit code into 4 (measured 2026-12-02 16:38, AINF-637).
    # A short outage is normal (Gitea restarts with a VPS switch); one that lasts UNREACHABLE_ALERT_SECS is not: then
    # one Telegram line and a failed unit (SystemdServiceFailed), or nothing would say so before NixFarmStale (8 d).
    mkdir -p "$LOGS"
    local rev; rev=$(head_rev) || rev=""
    if [ -z "$rev" ]; then
        local since now; now=$(date +%s)
        [ -s "$STATUS/unreachable_since" ] || echo "$now" > "$STATUS/unreachable_since"
        since=$(cat "$STATUS/unreachable_since")
        log "origin unreachable for $((now - since))s: $(tail -1 "$LOGS/ls-remote.err" 2>/dev/null)"
        if [ $((now - since)) -ge "${FARM_UNREACHABLE_ALERT_SECS:-1800}" ]; then
            [ -e "$STATUS/unreachable_alerted" ] || { notify "<b>nix-farm</b>: origin $REPO unreachable for $(( (now - since) / 60 )) min — nothing is being built ($(tail -1 "$LOGS/ls-remote.err" 2>/dev/null | cut -c1-200))"; touch "$STATUS/unreachable_alerted"; }
            return 1
        fi
        return 0
    fi
    rm -f "$STATUS/unreachable_since" "$STATUS/unreachable_alerted"
    should_build "$rev" || return 0
    build_rev "$rev"
}

case "${1:-}" in
    poll) take_lock 0 0 "another farm run holds $LOCK_FILE — poll skipped"; poll ;;
    build) take_lock "$LOCK_WAIT" 75 "another farm run held $LOCK_FILE for ${LOCK_WAIT}s — try again"; build_rev "${2:?rev}" ;;
    prune) take_lock "$LOCK_WAIT" 75 "another farm run held $LOCK_FILE for ${LOCK_WAIT}s — try again"; prune; write_metrics ;;
    rollout)
        case "${2:-}" in
            "") rc=0; with_rollout_lock 60 rollout_collect || rc=$?
                if [ "$rc" = 75 ]; then log "another writer held $ROLLOUT_LOCK_FILE for 60 s — rollout collection skipped"; elif [ "$rc" != 0 ]; then exit "$rc"; fi ;;
            revert) rc=0; with_rollout_lock "$ROLLOUT_LOCK_WAIT" rollout_manual_revert "${3:-}" || rc=$?
                if [ "$rc" = 75 ]; then log "another writer held $ROLLOUT_LOCK_FILE for ${ROLLOUT_LOCK_WAIT}s — try again"; fi
                exit "$rc" ;;
            *) echo "usage: nix-farm.sh rollout [revert LOCK]"; exit 2 ;;
        esac ;;
    weekly)
        rc=0; farm_lock "$LOCK_WAIT" || rc=$?
        if [ "$rc" != 0 ]; then
            if [ "$rc" = 2 ]; then log "cannot open the farm lock $LOCK_FILE"; notify "<b>nix-farm weekly</b>: cannot open the farm lock $LOCK_FILE — no candidate this week"
            else log "another farm run held $LOCK_FILE for ${LOCK_WAIT}s — giving up"; notify "<b>nix-farm weekly</b>: another farm run held the lock for ${LOCK_WAIT}s — no candidate this week"; fi
            exit 1
        fi
        weekly ;;
    candidate)
        MANUAL=1; COMMIT=0; WK="nix-farm candidate (manual)"; UPDATE_INPUTS=${FARM_CANDIDATE_INPUTS:-$UPDATE_INPUTS}
        # the unit's exit code does not survive the oneshot going inactive (measured for dotfiles-deploy-now): a file does
        if [ -n "${FARM_RC_FILE:-}" ]; then trap 'echo $? >"$FARM_RC_FILE"' EXIT; fi
        take_lock "$LOCK_WAIT" 75 "another farm run held $LOCK_FILE for ${LOCK_WAIT}s — try again"
        weekly ;;
    # the lock of the last candidate (lock-rollout checks its sha against candidate_meta.lock_sha)
    candidate-lock) cat "$STATUS/candidate/flake.lock" ;;
    # no \" inside the python: within single shell quotes the backslashes reach python and the f-string is a syntax error
    status) for f in "$STATUS"/*.json; do [ "$(basename "$f")" = index.json ] && continue; [ -f "$f" ] && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("%-12s %-6s %s %5ss %s" % (d["profile"], d["status"], d["rev"][:8], d["duration"], d.get("out","")))' "$f"; done ;;
    *) echo "usage: nix-farm.sh poll|build REV|prune|status|weekly|rollout [revert LOCK]|candidate|candidate-lock"; exit 2 ;;
esac
