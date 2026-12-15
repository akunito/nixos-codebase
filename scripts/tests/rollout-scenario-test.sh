#!/usr/bin/env bash
# End-to-end fake machine of the staged flake.lock rollout (AINF-637 phase 7): the real scripts/nix-farm.sh (FARM_COMMIT=1,
# rollout record, collector, revert) and four real scripts/autoSystemDeploy.sh nodes in enforce mode plus the second pass
# (scripts/autoSystemDeploy-recheck.sh), all on one bare origin. Prometheus = the nodes' autodeploy_lock.prom files kept as a
# last_over_time history; the farm index reaches the nodes through a curl stub. Time moves by shifting the record's
# first_seen, the nodes' deploy_ts and the Prometheus samples back (the scripts read the real clock), then one collector run
# republishes the index as the 2-min timer would; the NAS window uses AUTODEPLOY_CLOCK_HM.
# The timers' calendars are not run here: each step is the run the plan's calendar (§3.5) would start.
#   friday     bot commit Fri 13:00 → NAS deploys 16:30 → VPS (scheduled any time before) holds until NAS confirmed, one line;
#              NAS second pass 20:40 → confirmed → VPS Sat 08:20 deploys, 12:40 confirmed → record done (+ one line);
#              DESK_A held Fri 18:30 (VPS pending, < 26 h), deploys Sat 16:00; LAPTOP_A held silently until 44 h, Sun 10:00;
#              both informational rings show up as deployed in the done record (AINF-701)
#   suspect    NAS second pass red: VPS held through Sunday, never on a timeout; > 48 h → one "still rolling" line naming NAS
#   red        NAS rolled back (failed) → the farm reverts the lock on main → VPS, DESK_A, LAPTOP_A deploy main without
#              any lock change, the NAS stays in cooldown, the reverted lock is never committed again
#   forged     AINF-706: NAS_PROD phases written on the VPS (failed, then confirmed) neither revert the lock nor release the
#              VPS; the NAS's own phases still count
#   lost       VPS red after NAS confirmed → the revert lands but the collector dies before rewriting the record → the poll
#              records the revert (not a human record) → the NAS, on the bad lock, keeps it; the bad lock is listed reverted
# Usage: scripts/tests/rollout-scenario-test.sh   (exit 0 = all pass; FARM_BODY / NODE_BODY / RECHECK_BODY test other bodies)
# shellcheck disable=SC2016 # the stubs' bodies expand when they run, not here
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
FARM_BODY=${FARM_BODY:-$here/scripts/nix-farm.sh}
NODE_BODY=${NODE_BODY:-$here/scripts/autoSystemDeploy.sh}
RECHECK_BODY=${RECHECK_BODY:-$here/scripts/autoSystemDeploy-recheck.sh}
[ "$(id -u)" != 0 ] || { echo "run as a normal user: a stub that slipped through must not be able to touch the real system"; exit 2; }
for v in AUTODEPLOY_NOTIFY AUTODEPLOY_SYSTEM_PROFILE AUTODEPLOY_HM AUTODEPLOY_LOG_DIR AUTODEPLOY_STATE_DIR AUTODEPLOY_KEY AUTODEPLOY_TEXTFILE_DIR; do
    grep -q "$v" "$NODE_BODY" || { echo "refusing: $NODE_BODY does not honour $v"; exit 2; }
done
grep -q FARM_NOTIFY "$FARM_BODY" || { echo "refusing: $FARM_BODY does not honour FARM_NOTIFY"; exit 2; }
T=$(mktemp -d "${TMPDIR:-/tmp}/rollout-scenario.XXXXXX"); T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL $1: got '$2' want '$3'"; echo "       last run: $(grep -v pam_unix "$T/out" 2>/dev/null | tail -3 | tr '\n' '|' | cut -c1-300)"; fi; }
cnt() { local n; n=$(grep -cF -- "$2" "$1" 2>/dev/null); echo "${n:-0}"; }
REAL_PATH=$PATH
NODES="NAS_PROD VPS_PROD DESK_A LAPTOP_A"

mkbin() { # $1 dir, $2 name, $3 body
    mkdir -p "$1"; printf '#!/usr/bin/env bash\n%s\n' "$3" >"$1/$2"; chmod +x "$1/$2"; }

setup() {
    rm -rf "${T:?}"/*; FW=$T/farm; mkdir -p "$FW/run" "$FW/prom" "$T/fbin" "$T/nbin"
    git config --file "$T/gitconfig" user.email t@t; git config --file "$T/gitconfig" user.name seed
    export GIT_CONFIG_GLOBAL="$T/gitconfig" NOTIFY_LOG="$T/notify" FARM_INDEX="$FW/run/index.json" FARM_STORE_DIR="$T/nixstore" AUTODEPLOY_STORE_DIR="$T/nixstore"  # never the real /nix/store, whatever the stubs do
    # --- farm stubs (paths baked in)
    mkbin "$T/fbin" runuser 'shift 3; exec "$@"'
    mkbin "$T/fbin" systemctl 'exit 3'
    mkbin "$T/fbin" chown 'exit 0'
    mkbin "$T/fbin" git-crypt 'exit 0'
    mkbin "$T/fbin" sleep 'exit 0'
    mkbin "$T/fbin" df 'printf "Avail\n500G\n"'
    mkbin "$T/fbin" infra-notify "echo \"farm: \$*\" >>'$T/notify'"
    mkbin "$T/fbin" nix "T='$T'"'
case "$1 ${2:-}" in
  "flake update") src=""; while [ $# -gt 0 ]; do [ "$1" = --flake ] && src=$2; shift; done; echo "lock $(cat "$T/next_lock")" >"$src/flake.lock"; exit 0 ;;
  "flake metadata") echo "{\"path\":\"\"}"; exit 0 ;;
  "store delete"|"path-info "*) exit 0 ;;
esac
if [ "$1" = build ]; then
  link=""; inst=""
  while [ $# -gt 0 ]; do case "$1" in --out-link) link=$2; shift ;; *"#nixosConfigurations."*) inst=$1 ;; esac; shift; done
  src=${inst%%#*}; p=${inst#*#nixosConfigurations.}; p=${p%%.*}; lock=$(git -C "$src" hash-object flake.lock)
  out="$T/fstore/$p-${lock:0:8}"; mkdir -p "$out"; ln -sfn "$out" "$link"; echo "$out"; exit 0
fi
exit 0'
    echo "full avg10=0.00 avg60=0.00 avg300=0.00 total=0" >"$T/psi"
    # --- node stubs ($W = the node's own dir, set per run)
    cat >"$T/mksys" <<'EOF'
#!/usr/bin/env bash
mkdir -p "$W/store/sys-$1/bin"
cat >"$W/store/sys-$1/bin/switch-to-configuration" <<'STC'
#!/usr/bin/env bash
me=$(cd "$(dirname "$0")/.." && pwd -P)
[ "$1" = switch ] && ln -sfn "$me" "$W/run/current-system"
exit 0
STC
chmod +x "$W/store/sys-$1/bin/switch-to-configuration"
EOF
    chmod +x "$T/mksys"
    mkbin "$T/nbin" runuser 'shift 3; exec "$@"'
    mkbin "$T/nbin" docker 'exit 0'
    mkbin "$T/nbin" sleep 'exit 0'
    mkbin "$T/nbin" nixos-generate-config 'exit 1'
    mkbin "$T/nbin" journalctl 'exit 0'
    mkbin "$T/nbin" systemd-inhibit 'while [ "${1#--}" != "$1" ]; do shift; done; exec "$@"'
    mkbin "$T/nbin" curl '[ -e "$W/index_down" ] && exit 22; cat "$FARM_INDEX"'
    mkbin "$T/nbin" infra-notify 'printf "%s: %s\n" "$(cat "$W/checkout/.active-profile")" "$*" >>"$NOTIFY_LOG"'
    mkbin "$T/nbin" systemctl 'case "$1" in is-active) exit 3 ;; show) [ "$2" = -P ] && { for u in "${@:4}"; do echo inactive; done; }; exit 0 ;; esac; exit 0'
    mkbin "$T/nbin" nix "M='$T/mksys'"'
case " $* " in *" build "*) ;; *) exit 0 ;; esac
n=$(( $(cat "$W/nsys" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$W/nsys"; link=""
while [ $# -gt 0 ]; do [ "$1" = --out-link ] && link=$2; shift; done
"$M" "B$n"; [ -n "$link" ] && ln -sfn "$W/store/sys-B$n" "$link"; echo "$W/store/sys-B$n"'
    mkbin "$T/nbin" nixos-rebuild "M='$T/mksys'"'
n=$(cat "$W/nsys"); name=B$n; "$M" "$name"
p=$W/nix/profiles/system; g=$(ls -d "$p"-*-link | sed -E "s#.*-([0-9]+)-link#\1#" | sort -n | tail -1); g=$((g+1))
ln -s "$W/store/sys-$name" "$p-$g-link"; ln -sfn "system-$g-link" "$p"; ln -sfn "$W/store/sys-$name" "$W/run/current-system"; exit 0'
    mkbin "$T/nbin" nix-env 'p=""; s=""; g=""
while [ $# -gt 0 ]; do case "$1" in -p|--profile) p=$2; shift ;; --set) s=$2; shift ;; --switch-generation) g=$2; shift ;; esac; shift; done
b=${p##*/}
if [ -n "$g" ]; then ln -sfn "$b-$g-link" "$p"; exit 0; fi
if [ -n "$s" ]; then n=$(ls -d "$p"-*-link | sed -E "s#.*-([0-9]+)-link#\1#" | sort -n | tail -1); n=$((n+1)); ln -s "$s" "$p-$n-link"; ln -sfn "$b-$n-link" "$p"; fi; exit 0'
    # --- origin: lock v1, the stub suite (per node: <node>/suite_rcs, one rc per line, default 0)
    git init -q -b main "$T/seed"
    ( cd "$T/seed" && mkdir -p scripts system && echo "lock v1" >flake.lock && echo "{ }" >flake.nix && echo "{ }" >system/hardware-configuration.nix \
        && printf '#!/bin/sh\nexit 0\n' >scripts/warm-binary-caches.sh \
        && printf '#!/usr/bin/env bash\ncase " $* " in *" --probe-pre "*) echo; exit 0 ;; esac\nN=$(dirname "$DOTFILES_DIR"); rc=$(head -1 "$N/suite_rcs" 2>/dev/null); [ -n "$rc" ] || rc=0\nsed -i 1d "$N/suite_rcs" 2>/dev/null\necho "suite $* -> $rc" >>"$N/suite_calls"\nexit "$rc"\n' >scripts/post-deploy-check.sh \
        && git add . && git commit -qm base )
    git clone -q --bare "$T/seed" "$T/origin.git"
    FARM_USER=$(id -un); export FARM_USER
    export FARM_HOME="$FW/home" FARM_REPO="$T/origin.git" FARM_BRANCH=main FARM_PROFILES="NAS_PROD VPS_PROD DESK_A LAPTOP_A" \
        FARM_PROM_DIR="$FW/prom" FARM_UPDATE_INPUTS=nixpkgs FARM_MIN_FREE_GB=50 FARM_GITCRYPT_KEY=/dev/null FARM_NOTIFY="$T/fbin/infra-notify" \
        FARM_RUN_DIR="$FW/run" FARM_IO_PSI="$T/psi" FARM_LOCK_WAIT=5 FARM_LOCK_FILE="$FW/farm.lock" FARM_COMMIT=1 \
        FARM_PROM_API="file:$T/promq.json" FARM_ROLLOUT_GATE_RINGS="NAS_PROD VPS_PROD" FARM_REVERT=1 FARM_ROLLOUT_ALERTS=1 \
        FARM_ROLLOUT_INSTANCES="NAS_PROD=nas VPS_PROD=monitoring DESK_A=desk_a LAPTOP_A=laptop_a"
    echo '{"data":{"result":[]}}' >"$T/promq.json"; echo '{}' >"$T/promhist.json"
    # the farm has built main before the record existed, then sees a plain commit: bootstrap record "done" for lock v1
    FARM_ROLLOUT_RINGS="" farm poll >/dev/null; export FARM_ROLLOUT_RINGS="NAS_PROD VPS_PROD DESK_A LAPTOP_A"
    ( cd "$T/seed" && echo x >x.txt && git add x.txt && git commit -qm plain && git push -q "$T/origin.git" main )
    farm poll >/dev/null
    H0=$(git -C "$T/origin.git" rev-parse main); L1=$(git -C "$T/origin.git" rev-parse main:flake.lock)
    for P in $NODES; do mknode "$P"; done
    : >"$T/notify"
}
mknode() { # a node that runs H0 / lock v1 as generation 2
    local N=$T/n/$1
    mkdir -p "$N/nix/profiles" "$N/run" "$N/state" "$N/logs" "$N/prom" "$N/store"
    W=$N "$T/mksys" OLD; W=$N "$T/mksys" A
    ln -s "$N/store/sys-OLD" "$N/nix/profiles/system-1-link"; ln -s "$N/store/sys-A" "$N/nix/profiles/system-2-link"
    ln -s system-2-link "$N/nix/profiles/system"; ln -s "$N/store/sys-A" "$N/run/current-system"
    printf '#!/bin/sh\nexit 0\n' >"$N/hm"; chmod +x "$N/hm"; echo key >"$N/key"
    git clone -q "$T/origin.git" "$N/checkout"; echo "$1" >"$N/checkout/.active-profile"
    printf '{"profile":"%s","rev":"%s","lock_sha":"%s","ts":%s,"status":"ok"}\n' "$1" "$H0" "$L1" "$(date +%s)" >"$N/logs/last-deploy.json"
}
farm() { PATH="$T/fbin:$REAL_PATH" bash "$FARM_BODY" "$@" >"$T/out" 2>&1; echo $?; }
node_env() { # $1 profile → the unit's environment for it (auto-deploy.nix + the profile's flags in the activation checklist)
    local N=$T/n/$1
    echo "W=$N PATH=$T/nbin:$REAL_PATH AUTODEPLOY_STATE_DIR=$N/state AUTODEPLOY_KEY=$N/key AUTODEPLOY_NOTIFY=$T/nbin/infra-notify AUTODEPLOY_LOG_DIR=$N/logs AUTODEPLOY_LIB=$N/checkout/scripts"
    echo "AUTODEPLOY_SYSTEM_PROFILE=$N/nix/profiles/system AUTODEPLOY_CURRENT_SYSTEM=$N/run/current-system AUTODEPLOY_HM=$N/hm AUTODEPLOY_TEXTFILE_DIR=$N/prom"
    echo "AUTODEPLOY_FARM_IP=127.0.0.1 AUTODEPLOY_FARM_WAIT_MAX=60 AUTODEPLOY_LOCK_PHASE_PY=$here/scripts/lock-phase.py AUTODEPLOY_SNAPSHOT_DIR=$N/snap AUTODEPLOY_LOCK_GATE=enforce"
    case "$1" in
        NAS_PROD) echo "AUTODEPLOY_LOCK_AFTER= AUTODEPLOY_LOCK_MIN_AGE_HOURS=0 AUTODEPLOY_RECHECK_AFTER_HOURS=4 AUTODEPLOY_RECHECK_WINDOW=16:30-22:30" ;;
        VPS_PROD) echo "AUTODEPLOY_LOCK_AFTER=NAS_PROD AUTODEPLOY_LOCK_MIN_AGE_HOURS=0 AUTODEPLOY_RECHECK_AFTER_HOURS=4" ;;
        DESK_A) echo "AUTODEPLOY_LOCK_AFTER=VPS_PROD AUTODEPLOY_LOCK_MIN_AGE_HOURS=26" ;;
        LAPTOP_A) echo "AUTODEPLOY_LOCK_AFTER=VPS_PROD AUTODEPLOY_LOCK_MIN_AGE_HOURS=44 AUTODEPLOY_LAPTOP=1" ;;
    esac
}
deploy() { # $1 profile [env…]: one scheduled autoSystemDeploy run
    local P=$1; shift
    # shellcheck disable=SC2046 # node_env is word lists of VAR=value without spaces in values
    env -i HOME="$HOME" GIT_CONFIG_GLOBAL="$GIT_CONFIG_GLOBAL" NOTIFY_LOG="$NOTIFY_LOG" FARM_INDEX="$FARM_INDEX" $(node_env "$P") "$@" \
        bash "$NODE_BODY" "$T/n/$P/checkout" "" >"$T/out" 2>&1; echo $?
}
recheck() { # $1 profile, $2 HHMM
    local P=$1
    # shellcheck disable=SC2046
    env -i HOME="$HOME" GIT_CONFIG_GLOBAL="$GIT_CONFIG_GLOBAL" NOTIFY_LOG="$NOTIFY_LOG" $(node_env "$P") AUTODEPLOY_CLOCK_HM="$2" AUTODEPLOY_SUITE="$T/n/$P/checkout/scripts/post-deploy-check.sh" \
        bash "$RECHECK_BODY" "$T/n/$P/checkout" >"$T/out" 2>&1; echo $?
}
scrape() { # every node's *.prom textfiles into the last_over_time history, written as the query response; the scrape labels are
    # the node's own (grafana.nix: instance = target name, job = <instance>_node), whatever profile a line claims (AINF-706)
    python3 - "$T/promhist.json" "$T/promq.json" "$T"/n/*/prom/*.prom <<'PY'
import json,os,re,sys
inst={"NAS_PROD":"nas","VPS_PROD":"monitoring","DESK_A":"desk_a","LAPTOP_A":"laptop_a"}
h=json.load(open(sys.argv[1]))
for f in sys.argv[3:]:
    i=inst.get(os.path.basename(os.path.dirname(os.path.dirname(f))))   # None: the glob matched nothing yet
    if not i: continue
    try: lines=open(f).read().splitlines()
    except Exception: continue
    for l in lines:
        m=re.match(r'nixos_autodeploy_lock_phase\{profile="([^"]*)",lock="([^"]*)",phase="([^"]*)"\} (\d+)',l)
        if m: h["%s|%s|%s|%s|%s" % (m.groups()[:3]+(i,i+"_node"))]=m.group(4)
json.dump(h,open(sys.argv[1],"w"))
json.dump({"data":{"result":[{"metric":dict(zip(("profile","lock","phase","instance","job"),k.split("|"))),"value":[0,v]} for k,v in h.items()]}},open(sys.argv[2],"w"))
PY
}
collect() { scrape; farm rollout; }
advance() { # $1 hours: the record, every node's deploy and every Prometheus sample look that much older
    python3 - "$1" "$T/promhist.json" "$FW/home/status/rollout/rollout.json" "$T"/n/*/state/lock-status.json <<'PY'
import json,sys
d=int(float(sys.argv[1])*3600)
h=json.load(open(sys.argv[2])); json.dump({k:str(int(v)-d) for k,v in h.items()},open(sys.argv[2],"w"))
for f in sys.argv[3:]:
    try: r=json.load(open(f))
    except Exception: continue
    for k in ("first_seen","ts","deploy_ts"):
        if k in r and isinstance(r[k],int): r[k]-=d
    json.dump(r,open(f,"w"))
PY
    collect >/dev/null   # the collector runs every 2 min: it republishes the index the nodes read
}
rec() { python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(eval(sys.argv[2]))' "$FW/home/status/rollout/rollout.json" "$1" 2>&1 | tail -1; }
ring() { rec "d['rings'].get('$1',{}).get('phase')"; }
running_lock() { python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("lock_sha"))' "$T/n/$1/logs/last-deploy.json"; }
phase_of() { python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(d["lock_sha"][:8],d["phase"])' "$T/n/$1/state/lock-status.json" 2>/dev/null || echo none; }
tgn() { cnt "$T/notify" "$1"; }
friday() { # Fri 13:00: the weekly bump commits lock v2
    echo v2 >"$T/next_lock"
    ok "Fri 13:00 weekly: committed" "$(farm weekly)|$(tgn 'committed')" "0|1"
    H1=$(git -C "$T/origin.git" rev-parse main); L2=$(git -C "$T/origin.git" rev-parse main:flake.lock)
    ok "the bot's commit is built for every profile (known defect: status kept the old rev)" "$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(sorted({(p["rev"],p["lock_sha"],p["status"]) for p in d["profiles"].values()}))' "$FARM_INDEX")" "[('$H1', '$L2', 'ok')]"
    ok "weekly record rolling, rings pending" "$(rec '(d["mode"],d["state"],d["lock_sha"])')|$(collect)|$(ring NAS_PROD)" "('weekly', 'rolling', '$L2')|0|pending"
}

echo "== friday: Friday → Sunday, every ring green"
setup; friday
advance 0.5
ok "Fri 13:30 VPS (any run before NAS proves it): held, one line" "$(deploy VPS_PROD)|$(running_lock VPS_PROD)|$(tgn 'VPS_PROD: send <b>autoSystemDeploy VPS_PROD</b>: lock')" "75|$L1|1"
advance 3
ok "Fri 16:30 NAS: deploys lock v2" "$(deploy NAS_PROD)|$(running_lock NAS_PROD)|$(phase_of NAS_PROD)" "0|$L2|${L2:0:8} deployed"
ok "collector: NAS deployed" "$(collect)|$(ring NAS_PROD)" "0|deployed"
ok "Fri 17:20 VPS: still held (NAS only deployed), no second line" "$(deploy VPS_PROD)|$(running_lock VPS_PROD)|$(tgn 'VPS_PROD: send <b>autoSystemDeploy VPS_PROD</b>: lock')" "75|$L1|1"
ok "Fri 17:40 NAS second pass: too early" "$(recheck NAS_PROD 1740)|$(phase_of NAS_PROD)" "0|${L2:0:8} deployed"
ok "Fri 18:30 DESK_A: held (VPS pending), one line" "$(deploy DESK_A)|$(running_lock DESK_A)|$(tgn 'DESK_A: send <b>autoSystemDeploy DESK_A</b>: lock')" "75|$L1|1"
ok "Fri 18:30 LAPTOP_A: held, silent" "$(deploy LAPTOP_A)|$(running_lock LAPTOP_A)|$(tgn 'LAPTOP_A:')" "75|$L1|0"
advance 4.2
ok "Fri 20:40 NAS second pass: confirmed" "$(recheck NAS_PROD 2040)|$(phase_of NAS_PROD)" "0|${L2:0:8} confirmed"
ok "collector: NAS confirmed, record still rolling" "$(collect)|$(ring NAS_PROD)|$(rec 'd["state"]')" "0|confirmed|rolling"
advance 11.7
ok "Sat 08:20 VPS: deploys lock v2, no new held line" "$(deploy VPS_PROD)|$(running_lock VPS_PROD)|$(tgn 'held by the gate')" "0|$L2|2"
ok "collector: VPS deployed, still rolling" "$(collect)|$(ring VPS_PROD)|$(rec 'd["state"]')" "0|deployed|rolling"
ok "Sat 09:00 DESK_A retry (if any): held, no second line" "$(deploy DESK_A)|$(tgn 'DESK_A: send <b>autoSystemDeploy DESK_A</b>: lock')" "75|1"
advance 4.3
ok "Sat 12:40 VPS second pass: confirmed" "$(recheck VPS_PROD 1240)|$(phase_of VPS_PROD)" "0|${L2:0:8} confirmed"
ok "collector: record done, one 'proven' line" "$(collect)|$(rec 'd["state"]')|$(tgn "lock ${L2:0:8} (weekly) proven — NAS_PROD confirmed, VPS_PROD confirmed")" "0|done|1"
advance 3.4
ok "Sat 16:00 DESK_A: 27 h old, VPS confirmed → deploys" "$(deploy DESK_A)|$(running_lock DESK_A)" "0|$L2"
advance 2
ok "Sat 18:00 LAPTOP_A retry: 29 h < 44 h → held, silent" "$(deploy LAPTOP_A)|$(running_lock LAPTOP_A)|$(tgn 'LAPTOP_A:')" "75|$L1|0"
advance 16
ok "Sun 10:00 LAPTOP_A: 45 h → deploys" "$(deploy LAPTOP_A)|$(running_lock LAPTOP_A)" "0|$L2"
ok "collector: informational rings recorded after done (AINF-701), state stays done" "$(collect)|$(rec 'd["state"]')|$(ring DESK_A)|$(ring LAPTOP_A)|$(rec 'd["rings"]["VPS_PROD"]["phase"]')" "0|done|deployed|deployed|confirmed"
ok "no revert, no stalled line, nothing failed" "$(tgn 'REVERTED')|$(tgn 'still rolling')|$(tgn 'ROLLED BACK')|$(git -C "$T/origin.git" rev-parse main)" "0|0|0|$H1"
ok "Telegram budget: committed, 2 held lines, 4 deploy notes, proven" "$(wc -l <"$T/notify")" 8

echo "== suspect: NAS second pass red — the next ring waits, never on a timeout"
setup; friday; advance 3.5
deploy NAS_PROD >/dev/null; collect >/dev/null; advance 4.2
echo 1 >"$T/n/NAS_PROD/suite_rcs"
ok "Fri 20:40 NAS second pass red: suspect, one line" "$(recheck NAS_PROD 2040)|$(phase_of NAS_PROD)|$(tgn 'SUSPECT')" "0|${L2:0:8} suspect|1"
ok "collector: NAS suspect, no revert (a second pass never reverts)" "$(collect)|$(ring NAS_PROD)|$(git -C "$T/origin.git" rev-parse main)" "0|suspect|$H1"
advance 12
ok "Sat 08:20 VPS: held" "$(deploy VPS_PROD)|$(running_lock VPS_PROD)" "75|$L1"
advance 24
ok "Sun 08:20 VPS: held again, no second line" "$(deploy VPS_PROD)|$(running_lock VPS_PROD)|$(tgn 'VPS_PROD: send <b>autoSystemDeploy VPS_PROD</b>: lock')" "75|$L1|1"
advance 13
ok "> 48 h (56): one 'still rolling' line naming NAS suspect and VPS" "$(collect)|$(tgn "lock ${L2:0:8} (weekly) still rolling after 56 h — waiting on NAS_PROD suspect, VPS_PROD pending")" "0|1"
ok "Sun 21:20 VPS: still held (no timeout)" "$(deploy VPS_PROD)|$(running_lock VPS_PROD)" "75|$L1"
ok "only one 'still rolling' line" "$(collect)|$(tgn 'still rolling')" "0|1"

echo "== red: NAS rolled back → the farm reverts the lock → nobody else moves"
setup; friday; advance 3.5
echo 1 >"$T/n/NAS_PROD/suite_rcs"
ok "Fri 16:30 NAS: red suite → rolled back, failed, cooldown" "$(deploy NAS_PROD)|$(phase_of NAS_PROD)|$([ -e "$T/n/NAS_PROD/state/cooldown" ] && echo cooldown)|$(running_lock NAS_PROD)" "1|${L2:0:8} failed|cooldown|$L1"
ok "Fri 17:20 VPS: held (NAS not confirmed)" "$(deploy VPS_PROD)|$(running_lock VPS_PROD)" "75|$L1"
ok "collector: NAS failed → lock reverted on main" "$(collect)|$(git -C "$T/origin.git" show main:flake.lock)|$(rec '(d["mode"],d["state"],d["lock_sha"])')|$(tgn "lock ${L2:0:8} REVERTED to ${L1:0:8}")" "0|lock v1|('revert', 'done', '$L1')|1"
ok "the poll builds the revert commit" "$(farm poll)|$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["profiles"]["VPS_PROD"]["lock_sha"])' "$FARM_INDEX")" "0|$L1"
advance 15
ok "Sat 08:20 VPS: deploys main, lock unchanged (v1)" "$(deploy VPS_PROD)|$(running_lock VPS_PROD)|$(phase_of VPS_PROD)" "0|$L1|none"
advance 8
ok "Sat 16:00 DESK_A: lock unchanged (v1)" "$(deploy DESK_A)|$(running_lock DESK_A)" "0|$L1"
ok "LAPTOP_A: nothing to do (lock unchanged, last deploy fresh)" "$(deploy LAPTOP_A)|$(running_lock LAPTOP_A)" "0|$L1"
ok "NAS: cooldown keeps it still until a human looks" "$(deploy NAS_PROD)|$(cnt "$T/out" 'cooldown stamp present')" "0|1"
ok "no node ever ran lock v2 but the NAS" "$(for P in VPS_PROD DESK_A LAPTOP_A; do phase_of "$P"; done | tr '\n' ' ')" "none none none "
echo v2 >"$T/next_lock"
ok "next Friday bumps to the same lock: not committed again" "$(farm weekly)|$(git -C "$T/origin.git" show main:flake.lock)|$(tgn 'is one that was reverted earlier')" "0|lock v1|1"

echo "== lost: the revert lands, its record does not — the poll records it"
setup; friday; advance 3.5
deploy NAS_PROD >/dev/null; collect >/dev/null; advance 4.2; recheck NAS_PROD 2040 >/dev/null; collect >/dev/null; advance 11.7
echo 1 >"$T/n/VPS_PROD/suite_rcs"
ok "Sat 08:20 VPS: red → rolled back, failed" "$(deploy VPS_PROD)|$(phase_of VPS_PROD)" "1|${L2:0:8} failed"
REAL_GIT=$(PATH=$REAL_PATH command -v git)
printf '#!/usr/bin/env bash\n"%s" "$@"; rc=$?\ncase " $* " in *" push "*) [ "$rc" = 0 ] && chmod 555 "%s" ;; esac\nexit $rc\n' "$REAL_GIT" "$FW/home/status/rollout" >"$T/fbin/git"; chmod +x "$T/fbin/git"
ok "collector: the revert lands on main, the record rewrite fails" "$(collect)|$(git -C "$T/origin.git" show main:flake.lock)|$(rec 'd["mode"]')|$(tgn 'could not be rewritten')" "0|lock v1|weekly|1"
rm -f "$T/fbin/git"; chmod 755 "$FW/home/status/rollout"
ok "the poll records the revert, the bad lock is listed" "$(farm poll)|$(rec '(d["mode"],d["lock_sha"],d["reverted"]["lock"])')|$(cut -d' ' -f1 "$FW/home/status/rollout/reverted")" "0|('revert', '$L1', '$L2')|$L2"
advance 1
ok "the NAS (on the bad lock) keeps it: held" "$(deploy NAS_PROD)|$(running_lock NAS_PROD)|$(cnt "$T/out" "main reverted lock ${L2:0:8} to ${L1:0:8}; this node runs ${L2:0:8} and keeps it")" "75|$L2|1"
ok "DESK_A (on the previous lock) sees no lock change" "$(deploy DESK_A)|$(running_lock DESK_A)" "0|$L1"

echo "== forged: a wheel process on the VPS writes NAS_PROD phases into the VPS's textfile dir (AINF-706, drill 2026-12-14)"
setup; friday; advance 3.5
deploy NAS_PROD >/dev/null; L2F=$L2
forge() { printf 'nixos_autodeploy_lock_phase{profile="NAS_PROD",lock="%s",phase="%s"} %s\n' "$L2F" "$1" "$(date +%s)" >"$T/n/VPS_PROD/prom/forged.prom"; }
forge failed
ok "a forged NAS failed from the VPS: no revert, NAS stays deployed" "$(collect)|$(ring NAS_PROD)|$(git -C "$T/origin.git" show main:flake.lock)|$(tgn REVERTED)" "0|deployed|lock v2|0"
forge confirmed
ok "a forged NAS confirmed from the VPS: NAS not confirmed" "$(collect)|$(ring NAS_PROD)" "0|deployed"
ok "VPS still held: the ring order holds" "$(deploy VPS_PROD)|$(running_lock VPS_PROD)" "75|$L1"
advance 4.2
ok "the NAS's own second pass still counts" "$(recheck NAS_PROD 2040)|$(collect)|$(ring NAS_PROD)" "0|0|confirmed"

echo "passed $pass, failed $fail"
[ "$fail" = 0 ]
