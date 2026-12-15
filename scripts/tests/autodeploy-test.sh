#!/usr/bin/env bash
# Tests of scripts/autoSystemDeploy.sh against a fake machine: a bare origin + a real checkout in a temp dir, the system
# profile and /run/current-system as symlinks there (AUTODEPLOY_SYSTEM_PROFILE / _CURRENT_SYSTEM), store paths whose
# bin/switch-to-configuration moves the fake current-system, and nix (build), nixos-rebuild, nix-env, systemctl, runuser,
# curl (farm index), docker, sleep, nixos-generate-config, infra-notify, home-manager, post-deploy-check as scripts.
#   green      clean switch, suite green: new system kept, status ok, last-deploy.json written, no cooldown
#   reboot     AINF-637 phase 5 (AUTODEPLOY_REBOOT_NOTE): booted vs the new profile → "reboot required: kernel …" or
#              "next boot picks up a new initrd" as an info note (status stays ok); nothing without the flag or after a rollback
#   red        suite red: back on the system that ran before (profile + current-system), cooldown, rollback notice
#   twice      AINF-637: a previous rollback left the bad generation the highest; the next red deploy goes back to the
#              RUNNING system, not into that generation (the old script did), and gen-before names the running one
#   inhibit    the switch is refused by a switch inhibitor (text on stderr, like the real one): profile restored,
#              "install.sh -b" Telegram, no suite, no cooldown, failure stamp
#   act4       switch exit 4 after activating: the suite decides (green → "warnswitch exited 4", install.sh's format; red → rollback)
#   noact      the switch fails without activating after moving the profile: profile restored and PRE_SYS re-applied
#              (boot default), checked (green → no cooldown; red → cooldown); exit 100 says "install.sh -b"; a failed
#              pre-build changes nothing and never reaches nixos-rebuild
#   late       nixos-rebuild returns while switch-to-configuration still runs: the script waits for that unit (550 s
#              → activation seen, suite runs); a unit still busy after exactly 600 s → hands off, profile untouched
#   laptop     a failed switch stamps the rev: the next scheduled laptop run skips it silently for 24 h (then retries),
#              a forced run deploys, a new commit deploys
#   hm         home-manager exit ≠ 0 or no binary: system kept, status warn, the note says why
#   backup     the build comes before the dump check; a dump "activating" delays the switch; one that never ends is
#              waited for at most AUTODEPLOY_BACKUP_WAIT_MAX; inactive / active-exited units do not count
#   gate       AINF-637 lock gate in log mode: lock unchanged → pass; moved → hold when the index is unreachable, has no
#              record, describes another lock, reverted the lock this node runs, a LockAfter ring is pending/deployed (forced: deployed
#              passes), or the lock is younger than LockMinAgeHours (scheduled only); confirmed / n/a / record "done"
#              pass; a record for another lock is polled up to FARM_WAIT_MAX first; the decision is one log line + autodeploy_gate.prom, and the deploy goes on either way; off = silent
#   enforce    AINF-637 phase 7: a hold is exit 75 before the checkout is touched (no build, no farm wait, last-deploy and
#              HEAD unchanged), nixos_autodeploy_lock_gate_held 1; one Telegram line per (node, lock) behind a stamp, a
#              laptop-mode node silent for 7 days then one line; forced runs: deployed suffices, no min age, every hold told
#              with the --accept-lock hint; --accept-lock = forced only, a ≥ 8-hex prefix of main's lock, logged + Telegram,
#              a revert record taken back = "lock downgrade" note; unreachable index holds; a revert record holds only the
#              node on the reverted lock (two bumps behind or no recorded lock: pass); log mode only says "would be
#              accepted" (no Telegram); a dry run sends no Telegram and leaves no stamp
#   deploy.sh  --accept-lock only with exactly one --profile (refused with --all, --group, two profiles, a bad sha)
#   phase      lock-status.json + autodeploy_lock.prom only when the deploy changed the lock: deployed (green and
#              network-degraded), failed (rollback), blocked (inhibitor, exit 100); forward-only per lock; pre-switch
#              failed system/user units recorded
#   stateful   AINF-637 phase 4, on a saved `nix store diff-closures` sample (VPS 496 → 533, ANSI included): watched
#              versions → one info note (status stays ok); snapshot of the changed gitea/headscale/grafana only, before the
#              switch, newest 3 sets kept; pg_dump failing or missing → warn note; red → the rollback message names the
#              stateful changes and the snapshot dir (or "no snapshot taken"); AINF-702: a watched "∅" whose name is in
#              both closures (fake `nix path-info -r`) → full version sets; absent on one side or listing failed → ∅ kept
#   warnonce   PostgreSQL collation drift, MariaDB upgrade needed, migration lines in a changed unit's journal and new
#              messages in PostgreSQL's log file: each a warn note once per value (stamps), the log read from the
#              pre-switch size on; suite WARN lines become notes
#   suite      the real post-deploy-check.sh on stubs: warn checks print "WARN: …" and keep exit 0; vaultwarden /alive
#              crit; relay crit only with the tailnet up; FAILED_SINCE + pre-switch sets; user units; NFS exports;
#              nvidia-* failures warn while a kernel-modules change is pending
#   stacks     homelab compose stacks (/etc/homelab-docker/stacks): every service running; crit stacks are a rollback only
#              when they ran before the switch (probe) and a container is missing/exited; created/restarting or a running
#              plane-deploy = warn; PRE_UP unset (a human) = crit; warn stacks only warn; the deploy's probe goes into
#              lock-status.json (pre_up) and the second pass judges with it
#   recheck    autoSystemDeploy-recheck.sh: waits N h after deployed, window, green → confirmed (deploy_ts and the
#              pre-switch sets passed to the suite), red → suspect + one Telegram line per lock, retried, green again →
#              confirmed + one line; rc 2 decides nothing; other phases, another running lock, a running deploy, a
#              system that changed during the pass → nothing written
# Not covered: real nixos-rebuild / switch-to-configuration / bootloader, the ssh fetch path and wait_origin, laptop
# battery/resume logic, the extra-homes step (needs nix build), git-crypt, the units' env.
# Usage: scripts/tests/autodeploy-test.sh   (exit 0 = all pass; BODY=path tests another body)
# shellcheck disable=SC2016 # the stubs' bodies expand when they run, not here
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
body=${BODY:-$here/scripts/autoSystemDeploy.sh}
[ "$(id -u)" != 0 ] || { echo "run as a normal user: a stub that slipped through must not be able to touch the real system"; exit 2; }
# a body that ignores these would reach the real Telegram relay, the real home-manager or /var/lib
for v in AUTODEPLOY_NOTIFY AUTODEPLOY_SYSTEM_PROFILE AUTODEPLOY_HM AUTODEPLOY_LOG_DIR AUTODEPLOY_STATE_DIR AUTODEPLOY_KEY AUTODEPLOY_TEXTFILE_DIR; do
    grep -q "$v" "$body" || { echo "refusing: $body does not honour $v"; exit 2; }
done
W=$(mktemp -d "${TMPDIR:-/tmp}/autodeploy-test.XXXXXX"); W=$(cd "$W" && pwd -P)
export W
# the suite takes runuser from the active system (2026-12-14): never this machine's real one, which refuses a non-root caller
export PDC_CURRENT_SYSTEM="$W/no-such-system"
SSHPID=""
trap 'kill "$SSHPID" 2>/dev/null; rm -rf "$W"' EXIT
pass=0; fail=0
ok() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL $1: got '$2' want '$3'"; echo "       last run: $(grep -v pam_unix "$W/out" 2>/dev/null | tail -3 | tr '\n' '|' | cut -c1-300)"; fi; }
fake() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$W/bin/$1"; chmod +x "$W/bin/$1"; }
cnt() { local n; n=$(grep -cF -- "$2" "$1" 2>/dev/null); echo "${n:-0}"; }
REAL_PATH=$PATH

setup() { # fresh machine running sys-A as generation 2, origin one commit ahead of the deployed rev
    rm -rf "${W:?}"/*; mkdir -p "$W/bin" "$W/store" "$W/nix/profiles" "$W/run" "$W/state" "$W/logs" "$W/prom" "$W/hm"
    cat >"$W/mksys" <<'EOF'
#!/usr/bin/env bash
mkdir -p "$W/store/sys-$1/bin"
cat >"$W/store/sys-$1/bin/switch-to-configuration" <<'STC'
#!/usr/bin/env bash
me=$(cd "$(dirname "$0")/.." && pwd -P)
echo "${me##*/} $1" >>"$W/stc"
[ "$1" = switch ] && ln -sfn "$me" "$W/run/current-system"
exit 0
STC
chmod +x "$W/store/sys-$1/bin/switch-to-configuration"
EOF
    chmod +x "$W/mksys"; "$W/mksys" OLD; "$W/mksys" A
    # two generations, like every real node (the old current_generation() parsed `ls` headers, absent with one link)
    ln -s "$W/store/sys-OLD" "$W/nix/profiles/system-1-link"
    ln -s "$W/store/sys-A" "$W/nix/profiles/system-2-link"; ln -s system-2-link "$W/nix/profiles/system"
    ln -s "$W/store/sys-A" "$W/run/current-system"
    fake runuser 'shift 3; exec "$@"'
    fake docker 'exit 0'
    fake sleep 'echo "$1" >>"$W/slept"; exit 0'
    fake nixos-generate-config 'exit 1'
    # index_next.json replaces index.json after $W/swap_after more fetches (a record the farm opens later)
    fake curl '[ -e "$W/index_down" ] && exit 22
if [ -s "$W/swap_after" ]; then n=$(cat "$W/swap_after"); if [ "$n" -le 0 ]; then mv "$W/index_next.json" "$W/index.json"; : >"$W/swap_after"; else echo $((n-1)) >"$W/swap_after"; fi; fi
cat "$W/index.json"'
    fake infra-notify 'printf "%s\n" "$*" >>"$W/notify"'
    # stateful (phase 4): psql answers from $W/pg_settings / $W/pg_drift, pg_dump/sqlite3 record and write, journalctl
    # prints $W/journal, mariadb-upgrade exits $W/maria_rc (0 = upgrade needed)
    fake psql 'case "$*" in *logging_collector*) [ -s "$W/pg_settings" ] && cat "$W/pg_settings" || exit 2 ;; *collation*) cat "$W/pg_drift" 2>/dev/null ;; esac; exit 0'
    fake pg_dump 'echo "pg_dump $*" >>"$W/calls"; [ -e "$W/pgdump_fail" ] && exit 1; [ -e "$W/pgdump_hang" ] && exec python3 -c "import time; time.sleep(60)"; echo "dump of ${@: -1}"'
    fake sqlite3 'echo "sqlite3 $*" >>"$W/calls"; f=${*: -1}; f=${f#.backup ?}; f=${f%?}; cp "${@: -2:1}" "$f"'
    # SYSLOG_IDENTIFIER=runuser (post-deploy-check's harness probe): libpam's syslog lines, written by the runuser stubs
    fake journalctl 'case "$*" in *SYSLOG_IDENTIFIER=runuser*) cat "$W/pamjournal" 2>/dev/null ;; *) cat "$W/journal" 2>/dev/null ;; esac; exit 0'
    fake mariadb-upgrade 'exit "$(cat "$W/maria_rc" 2>/dev/null || echo 1)"'
    fake mariadb 'cat "$W/maria_ver" 2>/dev/null || echo 11.4.13-MariaDB'
    fake systemd-inhibit 'echo "systemd-inhibit $*" >>"$W/calls"; while [ "${1#--}" != "$1" ]; do shift; done; exec "$@"'
    # list-units: backup units from $W/busy; the transient switch unit is busy for $W/stc_busy polls, then a "late"
    # switch finishes its activation ($W/late_sys)
    fake systemctl 'case "$1" in
  is-active) [ -e "$W/inactive_${3%.service}" ] && exit 3 ;;
  show) [ "$2" = -P ] && { for u in "${@:4}"; do cat "$W/state_$u" 2>/dev/null || echo inactive; done; exit 0; } ;;
  --failed) cat "$W/sys_failed" 2>/dev/null ;;
  --user) cat "$W/user_failed" 2>/dev/null ;;
  list-units) echo "systemctl $*" >>"$W/calls"
    case "$*" in
      *backup*)
        echo "mariadb-backup.service loaded inactive dead MariaDB daily"
        echo "postgresql-backup.service loaded active exited PostgreSQL daily"
        n=$(cat "$W/busy" 2>/dev/null || echo 0)
        [ "$n" -gt 0 ] && { echo "postgresql-backup-hourly.service loaded activating start PostgreSQL hourly"; echo $((n-1)) >"$W/busy"; } ;;
      *switch-to-configuration*)
        n=$(cat "$W/stc_busy" 2>/dev/null || echo 0)
        if [ "$n" -gt 0 ]; then echo "nixos-rebuild-switch-to-configuration.service loaded activating start switch"; echo $((n-1)) >"$W/stc_busy"
        elif [ -s "$W/late_sys" ]; then ln -sfn "$W/store/sys-$(cat "$W/late_sys")" "$W/run/current-system"; : >"$W/late_sys"; fi ;;
    esac ;;
esac
exit 0'
    fake nix 'echo "nix $*" >>"$W/calls"
case " $* " in *" diff-closures "*) cat "$W/dc" 2>/dev/null; exit 0 ;; *" path-info -r "*) p="${@: -1}"; cat "$W/closure-${p##*/}" 2>/dev/null; exit ;; *" store delete "*) p="${@: -1}"; [ -e "$W/del_fail" ] && exit 1; case "$p" in "$W"/nixstore/*) rm -rf "$p" ;; esac; exit 0 ;; *" build "*) ;; *) exit 0 ;; esac
[ "$(cat "$W/sw" 2>/dev/null)" = buildfail ] && { echo "error: builder for system.drv failed" >&2; exit 1; }
name=$(cat "$W/next_sys" 2>/dev/null || echo B); link=""
while [ $# -gt 0 ]; do [ "$1" = --out-link ] && link=$2; shift; done
"$W/mksys" "$name"; [ -n "$link" ] && ln -sfn "$W/store/sys-$name" "$link"
echo "$W/store/sys-$name"'
    fake nixos-rebuild 'echo "nixos-rebuild $*" >>"$W/calls"; sc=$(cat "$W/sw" 2>/dev/null || echo ok); name=$(cat "$W/next_sys" 2>/dev/null || echo B)
echo "building the system configuration..." >&2
[ "$sc" = buildfail ] && { echo "error: builder for system.drv failed" >&2; exit 1; }
"$W/mksys" "$name"; [ -s "$W/pglog_append" ] && cat "$W/pglog_append" >>"$W/pgdata/log/postgresql.log"
p=$W/nix/profiles/system; n=$(ls -d "$p"-*-link | sed -E "s#.*-([0-9]+)-link#\1#" | sort -n | tail -1); n=$((n+1))
ln -s "$W/store/sys-$name" "$p-$n-link"; ln -sfn "system-$n-link" "$p"
case "$sc" in
  inhibit) printf "Checking switch inhibitors...\nThere are changes to critical components of the system:\n\ndbus-implementation : dbus -> broker\n\nSwitching into this system is not recommended.\n" >&2; echo "Pre-switch checks failed" >&2; exit 1 ;;
  noact) echo "Failed to install bootloader" >&2; exit 1 ;;
  init100) echo "Warning: the new NixOS configuration has an init that is incompatible with the current configuration." >&2; exit 100 ;;
  late) echo "$name" >"$W/late_sys"; echo "Failed to wait for unit: Connection reset by peer" >&2; exit 1 ;;
  act4) ln -sfn "$W/store/sys-$name" "$W/run/current-system"; echo "warning: the following units failed: foo.service" >&2; exit 4 ;;
  *) ln -sfn "$W/store/sys-$name" "$W/run/current-system"; exit 0 ;;
esac'
    fake nix-env 'echo "nix-env $*" >>"$W/calls"; p=""; s=""; g=""
while [ $# -gt 0 ]; do case "$1" in -p|--profile) p=$2; shift ;; --set) s=$2; shift ;; --switch-generation) g=$2; shift ;; esac; shift; done
b=${p##*/}
if [ -n "$g" ]; then [ -e "$p-$g-link" ] || { echo "error: generation $g does not exist" >&2; exit 1; }; ln -sfn "$b-$g-link" "$p"; exit 0; fi
if [ -n "$s" ]; then n=$(ls -d "$p"-*-link | sed -E "s#.*-([0-9]+)-link#\1#" | sort -n | tail -1); n=$((n+1)); ln -s "$s" "$p-$n-link"; ln -sfn "$b-$n-link" "$p"; exit 0; fi
exit 1'
    printf '#!/usr/bin/env bash\necho "hm $*" >>"$W/calls"; exit "$(cat "$W/hm_rc" 2>/dev/null || echo 0)"\n' >"$W/hm/home-manager"; chmod +x "$W/hm/home-manager"
    echo key >"$W/key"
    git config --file "$W/gitconfig" user.email t@t; git config --file "$W/gitconfig" user.name seed
    export PATH="$W/bin:$REAL_PATH" GIT_CONFIG_GLOBAL="$W/gitconfig" \
        AUTODEPLOY_STATE_DIR="$W/state" AUTODEPLOY_KEY="$W/key" AUTODEPLOY_NOTIFY="$W/bin/infra-notify" AUTODEPLOY_LOG_DIR="$W/logs" AUTODEPLOY_LIB="$W/checkout/scripts" \
        AUTODEPLOY_SYSTEM_PROFILE="$W/nix/profiles/system" AUTODEPLOY_CURRENT_SYSTEM="$W/run/current-system" AUTODEPLOY_HM="$W/hm/home-manager" \
        AUTODEPLOY_TEXTFILE_DIR="$W/prom" AUTODEPLOY_BACKUP_WAIT_MAX=1200 AUTODEPLOY_FARM_IP=127.0.0.1 \
        AUTODEPLOY_LOCK_PHASE_PY="$here/scripts/lock-phase.py" AUTODEPLOY_SNAPSHOT_DIR="$W/snap" AUTODEPLOY_STORE_DIR="$W/nixstore" AUTODEPLOY_DROP_SOURCES=1
    unset AUTODEPLOY_REBOOT_NOTE AUTODEPLOY_BOOTED_SYSTEM AUTODEPLOY_SNAPSHOT_PG AUTODEPLOY_SNAPSHOT_SQLITE AUTODEPLOY_RECHECK_AFTER_HOURS AUTODEPLOY_RECHECK_WINDOW AUTODEPLOY_CLOCK_HM AUTODEPLOY_SUITE
    unset AUTODEPLOY_FARM_WAIT_MAX AUTODEPLOY_LOCK_GATE AUTODEPLOY_LOCK_AFTER AUTODEPLOY_LOCK_MIN_AGE_HOURS AUTODEPLOY_FORCE AUTODEPLOY_REDEPLOY AUTODEPLOY_MODE AUTODEPLOY_LAPTOP AUTODEPLOY_REQUIRE_FARM AUTODEPLOY_EXTRA_HOMES AUTODEPLOY_RC_FILE NIX_CONFIG
    git init -q -b main "$W/seed"
    ( cd "$W/seed" && mkdir -p scripts system && echo "lock v1" >flake.lock && echo "{ }" >system/hardware-configuration.nix \
        && printf '#!/bin/sh\nexit 0\n' >scripts/warm-binary-caches.sh \
        && printf '#!/usr/bin/env bash\ncase " $* " in *" --probe-pre "*) echo "probe-pre $*" >>"$W/suite_calls"; printf "%%s\\n" "$(cat "$W/pre_up" 2>/dev/null)"; exit 0 ;; esac\nrc=$(head -1 "$W/suite_rcs" 2>/dev/null); [ -n "$rc" ] || rc=0\nsed -i 1d "$W/suite_rcs" 2>/dev/null\necho "suite $* -> $rc" >>"$W/suite_calls"\necho "env FAILED_SINCE=${FAILED_SINCE:-} PRE_FAILED_UNITS=${PRE_FAILED_UNITS:-} PRE_FAILED_USER=${PRE_FAILED_USER:-}" >>"$W/suite_calls"\necho "pre_up=[${PRE_UP-unset}]" >>"$W/suite_calls"\n[ -s "$W/suite_switch" ] && ln -sfn "$W/store/sys-$(cat "$W/suite_switch")" "$W/run/current-system"\ncat "$W/suite_out" 2>/dev/null\nexit "$rc"\n' >scripts/post-deploy-check.sh \
        && git add . && git commit -qm deployed )
    git clone -q --bare "$W/seed" "$W/origin.git"
    git clone -q "$W/origin.git" "$W/checkout"; echo TESTP >"$W/checkout/.active-profile"
    D0=$(git -C "$W/checkout" rev-parse HEAD)
    printf '{"profile":"TESTP","rev":"%s","lock_sha":"x","generation":"1","ts":1,"status":"ok"}\n' "$D0" >"$W/logs/last-deploy.json"
    push_commit b
    H1=$(git -C "$W/origin.git" rev-parse main)
}
push_commit() { # a new commit on origin main, built by the farm ($2 = lock: it also moves flake.lock)
    ( cd "$W/seed" && echo "$1" >b.txt && { [ -z "${2:-}" ] || echo "lock $1" >flake.lock; } && git add b.txt flake.lock && git commit -qm "c $1" && git push -q "$W/origin.git" main )
    printf '{"profiles":{"TESTP":{"status":"ok","rev":"%s"}}}\n' "$(git -C "$W/origin.git" rev-parse main)" >"$W/index.json"
}
run() { bash "$body" "$W/checkout" "" 2>&1 | cat >"$W/out"; echo "${PIPESTATUS[0]}"; }
cur() { basename "$(readlink -f "$W/run/current-system")"; }
prof() { basename "$(readlink -f "$W/nix/profiles/system")"; }
gens() { find "$W/nix/profiles" -name 'system-*-link' | wc -l; }
deployed() { python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(d["rev"],d["status"])' "$W/logs/last-deploy.json"; }
line_of() { grep -nF -- "$1" "$W/out" | head -1 | cut -d: -f1; }
cooldown() { [ -e "$W/state/cooldown" ] && echo yes || echo no; }
stamp() { cut -d' ' -f1,3- "$W/state/switch-failed" 2>/dev/null; }   # rev + reason, without the timestamp
slept10() { grep -cx 10 "$W/slept" 2>/dev/null || true; }

echo "== green"
setup
ok "exit" "$(run)" 0
ok "running the new system" "$(cur)" sys-B
ok "profile on the new system" "$(prof)" sys-B
ok "suite ran once" "$(cnt "$W/suite_calls" suite)" 1
ok "status ok, no note" "$(cnt "$W/notify" 'deploy --status ok')|$(cnt "$W/notify" '--note')" "1|0"
ok "gen 2 → 3 reported" "$(cnt "$W/notify" '--gen-before 2 --gen-after 3')" 1
ok "last-deploy = head, ok" "$(deployed)" "$H1 ok"
ok "no cooldown" "$(cooldown)" no
ok "metrics status 1" "$(grep -c '^nixos_autodeploy_last_status 1' "$W/prom/autodeploy.prom" 2>/dev/null)" 1
ok "pre-build: same attribute and --impure as nixos-rebuild's switch" "$(grep '^nix .* build ' "$W/calls" | grep -c -- '--impure .*#nixosConfigurations."TESTP".config.system.build.toplevel$')" 1
ok "pre-build root removed after the switch" "$([ -e "$W/state/candidate" ] || [ -L "$W/state/candidate" ] && echo yes || echo no)" no

echo "== reboot note (AINF-637 phase 5): booted system vs the new profile, info only"
bootparts() { # sys kernel-version initrd-id
    local d=$W/store/sys-$1; mkdir -p "$W/store/mod-$2/lib/modules/$2" "$W/store/krn-$2" "$W/store/ird-$3" "$W/store/fw"
    ln -sfn "$W/store/krn-$2" "$d/kernel"; ln -sfn "$W/store/mod-$2" "$d/kernel-modules"; ln -sfn "$W/store/ird-$3" "$d/initrd"
    ln -sfn "$W/store/fw" "$d/firmware"; echo "root=fstab" >"$d/kernel-params"
}
for v in "6.12.120 i2|reboot required: kernel 6.12.119 → 6.12.120 (Plane ticket after it holds 1 h)" "6.12.119 i9|next boot picks up a new initrd (no reboot needed for it)"; do
    setup; "$W/mksys" B; bootparts A 6.12.119 i1; b=${v%%|*}; bootparts B ${b% *} ${b#* }; ln -sfn "$W/store/sys-A" "$W/run/booted-system"
    ok "reboot note: exit" "$(AUTODEPLOY_REBOOT_NOTE=1 AUTODEPLOY_BOOTED_SYSTEM="$W/run/booted-system" run)" 0
    ok "reboot note: status stays ok, note carried" "$(cnt "$W/notify" 'deploy --status ok')|$(cnt "$W/notify" "${v#*|}")" "1|1"
done
setup; "$W/mksys" B; bootparts A 6.12.119 i1; bootparts B 6.12.120 i2; ln -sfn "$W/store/sys-A" "$W/run/booted-system"
ok "reboot note: off without the flag" "$(AUTODEPLOY_BOOTED_SYSTEM="$W/run/booted-system" run)|$(cnt "$W/notify" 'reboot required')" "0|0"
setup; "$W/mksys" B; bootparts A 6.12.119 i1; bootparts B 6.12.120 i2; ln -sfn "$W/store/sys-A" "$W/run/booted-system"; printf '1\n0\n' >"$W/suite_rcs"
ok "reboot note: none after a rollback" "$(AUTODEPLOY_REBOOT_NOTE=1 AUTODEPLOY_BOOTED_SYSTEM="$W/run/booted-system" run)|$(cnt "$W/notify" 'reboot required')" "1|0"

echo "== red: the suite fails, back on the running system"
setup; printf '1\n0\n' >"$W/suite_rcs"
ok "exit 1" "$(run)" 1
ok "running sys-A again" "$(cur)" sys-A
ok "profile on sys-A" "$(prof)" sys-A
ok "rollback activated sys-A" "$(cnt "$W/stc" 'sys-A switch')" 1
ok "cooldown stamp" "$(cooldown)" yes
ok "re-check green (Telegram line + deploy note)" "$(cnt "$W/notify" 'checks green again on gen 2')" 2
ok "rollback notice gen 2 → 2" "$(cnt "$W/notify" 'deploy --status rollback --profile TESTP')|$(cnt "$W/notify" '--gen-before 2 --gen-after 2')" "1|1"
ok "last-deploy untouched" "$(deployed)" "$D0 ok"

echo "== twice: a second red deploy after a rollback"
setup; "$W/mksys" BAD; ln -s "$W/store/sys-BAD" "$W/nix/profiles/system-3-link"   # rolled back from gen 3: profile → 2, gen 3 is the highest
echo C >"$W/next_sys"; printf '1\n0\n' >"$W/suite_rcs"
ok "exit 1" "$(run)" 1
ok "running sys-A, not the bad generation" "$(cur)" sys-A
ok "profile on sys-A" "$(prof)" sys-A
ok "sys-BAD never activated" "$(cnt "$W/stc" 'sys-BAD')" 0
ok "gen-before names the running generation" "$(cnt "$W/notify" '--gen-before 2 ')" 1

echo "== inhibit: the switch is refused by a switch inhibitor"
setup; echo inhibit >"$W/sw"
ok "exit 1" "$(run)" 1
ok "still running sys-A" "$(cur)" sys-A
ok "profile restored to sys-A" "$(prof)" sys-A
ok "restored by switching back to gen 2 (no new generation)" "$(gens)|$(readlink "$W/nix/profiles/system")" "3|system-2-link"
ok "nothing re-activated" "$(cnt "$W/stc" switch)" 0
ok "no suite" "$(cnt "$W/suite_calls" suite)" 0
ok "boot-mode deploy (Telegram line + deploy note)" "$(cnt "$W/notify" 'install.sh -b')" 2
ok "Telegram names the inhibitor, HTML-escaped" "$(cnt "$W/notify" 'dbus-implementation : dbus -&gt; broker')" 1
ok "the switch output is still in the log" "$(cnt "$W/out" 'There are changes to critical components')" 1
ok "no cooldown" "$(cooldown)" no
ok "deploy notice failed" "$(cnt "$W/notify" 'deploy --status failed')" 1
ok "failure stamped for this rev" "$(stamp)" "$H1 switch inhibitor"

echo "== act4: switch exit 4 after activating"
setup; echo act4 >"$W/sw"
ok "suite green: exit 0" "$(run)" 0
ok "new system kept" "$(cur)|$(prof)" "sys-B|sys-B"
ok "suite ran" "$(cnt "$W/suite_calls" suite)" 1
ok "status warn with the switch exit" "$(cnt "$W/notify" 'deploy --status warn')|$(cnt "$W/notify" 'switch exited 4')" "1|1"
ok "last-deploy warn with the reason (waybar prints status[4:])" "$(deployed)" "$H1 warnswitch exited 4"
setup; echo act4 >"$W/sw"; printf '1\n0\n' >"$W/suite_rcs"
ok "suite red: exit 1" "$(run)" 1
ok "rolled back to sys-A" "$(cur)|$(prof)" "sys-A|sys-A"
ok "cooldown stamp" "$(cooldown)" yes
ok "rollback notice" "$(cnt "$W/notify" 'deploy --status rollback')" 1

echo "== noact: the switch fails without activating"
setup; echo noact >"$W/sw"
ok "exit 1" "$(run)" 1
ok "still running sys-A" "$(cur)" sys-A
ok "profile restored to sys-A" "$(prof)" sys-A
ok "sys-A re-applied (boot default, stopped units)" "$(cnt "$W/stc" 'sys-A switch')" 1
ok "re-check only" "$(cnt "$W/suite_calls" 'suite')|$(cnt "$W/suite_calls" '--quiet')" "1|1"
ok "Telegram: nothing activated, re-applied, green" "$(cnt "$W/notify" 'nothing activated; gen 2 re-applied, checks green')" 2
ok "no cooldown" "$(cooldown)" no
ok "failure stamped" "$(stamp)" "$H1 switch exit 1"
setup; echo noact >"$W/sw"; echo 1 >"$W/suite_rcs"
ok "re-check red: exit 1" "$(run)" 1
ok "needs a human + cooldown" "$(cnt "$W/notify" 'checks FAILING — needs a human')|$(cooldown)" "2|yes"
setup; echo init100 >"$W/sw"
ok "exit 100: exit 1" "$(run)" 1
ok "exit 100: boot-mode deploy named" "$(cnt "$W/notify" 'new init interface: needs install.sh -b + reboot')" 2
ok "exit 100: sys-A re-applied" "$(cur)|$(prof)|$(cnt "$W/stc" 'sys-A switch')" "sys-A|sys-A|1"
setup; echo buildfail >"$W/sw"
ok "build failure: exit 1" "$(run)" 1
ok "nixos-rebuild never ran" "$(cnt "$W/calls" nixos-rebuild)" 0
ok "no generation added, no nix-env call" "$(gens)|$(cnt "$W/calls" nix-env)" "2|0"
ok "still on sys-A" "$(cur)|$(prof)" "sys-A|sys-A"
ok "build failure stamped" "$(stamp)" "$H1 build failed"

echo "== late: nixos-rebuild returns before switch-to-configuration ends"
setup; echo late >"$W/sw"; echo 55 >"$W/stc_busy"
ok "exit 0" "$(run)" 0
ok "waited 550 s for the unit" "$(slept10)" 55
ok "the late activation was seen: new system kept" "$(cur)|$(prof)" "sys-B|sys-B"
ok "suite ran, warn note" "$(cnt "$W/suite_calls" suite)|$(cnt "$W/notify" 'switch exited 1')" "1|1"
setup; echo late >"$W/sw"; echo 100000 >"$W/stc_busy"
ok "never ends: exit 1" "$(run)" 1
ok "waited exactly 600 s" "$(slept10)" 60
ok "hands off: profile untouched, no nix-env, no re-apply" "$(prof)|$(cnt "$W/calls" nix-env)|$(cnt "$W/stc" switch)" "sys-B|0|0"
ok "Telegram: check by hand, no cooldown" "$(cnt "$W/notify" 'still running after 600s')|$(cooldown)" "2|no"

echo "== laptop: a failed rev is not retried every 3 h"
setup; echo inhibit >"$W/sw"
ok "laptop: failure exit 1" "$(AUTODEPLOY_LAPTOP=1 run)" 1
rm -f "$W/sw"; n=$(cnt "$W/notify" ''); nr=$(cnt "$W/calls" nixos-rebuild)
ok "laptop: same rev skipped (exit 0)" "$(AUTODEPLOY_LAPTOP=1 run)" 0
ok "laptop: silent, no build, no switch" "$(cnt "$W/notify" '')|$(cnt "$W/calls" nixos-rebuild)|$(cnt "$W/out" 'min ago (switch inhibitor)')" "$n|$nr|1"
ok "laptop: forced run deploys it" "$(AUTODEPLOY_LAPTOP=1 AUTODEPLOY_FORCE=1 run)|$(cur)" "0|sys-B"
ok "laptop: green deploy clears the stamp" "$([ -e "$W/state/switch-failed" ] && echo yes || echo no)" no
echo "$H1 $(date +%s) switch inhibitor" >"$W/state/switch-failed"; echo C >"$W/next_sys"; push_commit c lock   # laptops deploy only when the lock moved
ok "laptop: a new commit deploys" "$(AUTODEPLOY_LAPTOP=1 run)|$(cur)" "0|sys-C"
setup; echo build >"$W/next_sys"; echo "$H1 $(( $(date +%s) - 86500 )) build failed" >"$W/state/switch-failed"
ok "laptop: a stamp older than 24 h expires, the rev is retried" "$(AUTODEPLOY_LAPTOP=1 run)|$(cur)" "0|sys-build"
setup; echo "$H1 $(( $(date +%s) - 86000 )) build failed" >"$W/state/switch-failed"
ok "laptop: a stamp younger than 24 h still skips" "$(AUTODEPLOY_LAPTOP=1 run)|$(cur)|$(cnt "$W/out" '(build failed)')" "0|sys-A|1"

echo "== hm: home-manager is not critical, but it is reported"
setup; echo 1 >"$W/hm_rc"
ok "exit 0" "$(run)" 0
ok "system kept" "$(cur)" sys-B
ok "status warn + note" "$(cnt "$W/notify" 'deploy --status warn')|$(cnt "$W/notify" 'home-manager switch exited 1')" "1|1"
setup; export AUTODEPLOY_HM="$W/hm/none"
ok "no binary: exit 0" "$(run)" 0
ok "note: skipped" "$(cnt "$W/notify" 'home-manager skipped: no binary')" 1

echo "== backup: no switch under a running dump"
setup; echo 3 >"$W/busy"
ok "exit 0" "$(run)" 0
ok "waited, logged once" "$(cnt "$W/out" 'database backup running (postgresql-backup-hourly.service)')" 1
ok "done after 45 s" "$(cnt "$W/out" 'database backup done after 45s')" 1
b=$(line_of 'building '); w0=$(line_of 'database backup running'); w=$(line_of 'database backup done'); s=$(line_of 'nixos-rebuild switch (gen')
ok "build → dump wait → switch" "$([ -n "$b" ] && [ -n "$w0" ] && [ -n "$w" ] && [ -n "$s" ] && [ "$b" -lt "$w0" ] && [ "$w" -lt "$s" ] && echo yes || echo no)" yes
ok "polled until idle" "$(grep -c 'list-units' "$W/calls")" 4
setup; echo 1000 >"$W/busy"; export AUTODEPLOY_BACKUP_WAIT_MAX=60
ok "never-ending dump: exit 0" "$(run)" 0
ok "gave up after the bound" "$(cnt "$W/out" 'still running after 1 min')" 1
ok "and switched" "$(cur)" sys-B
setup
ok "idle units: exit 0" "$(run)" 0
ok "inactive / active-exited dumps do not wait" "$(cnt "$W/out" 'database backup')" 0

echo "== gate: the lock gate in log mode (AINF-637 phase 3)"
rollout() { python3 -c 'import json,sys;f=sys.argv[1];d=json.load(open(f));d["rollout"]=eval(sys.argv[2]);json.dump(d,open(f,"w"))' "$W/index.json" "$1"; }
gate() { grep -o 'lock gate .*' "$W/out" | head -1; }
gate_metric() { grep '^nixos_autodeploy_lock_gate_would_hold' "$W/prom/autodeploy_gate.prom" 2>/dev/null | cut -d' ' -f2; }
lstat0() { python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(eval(sys.argv[2]))' "$W/state/lock-status.json" "$1" 2>&1 | tail -1; }
g_setup() { setup; L0=$(git -C "$W/origin.git" rev-parse main:flake.lock); NOW=$(date +%s); export AUTODEPLOY_LOCK_GATE=log AUTODEPLOY_LOCK_AFTER=VPS_PROD; }
rec_for() { rollout "{'lock_sha':'$L0','mode':'${2:-weekly}','state':'${3:-rolling}','first_seen':$((NOW - ${4:-3600})),'rings':{'VPS_PROD':{'phase':'$1','ts':1}}}"; }
setup
ok "gate off: exit 0" "$(run)" 0
ok "gate off: no gate line, no gate metric" "$(cnt "$W/out" 'lock gate')|$([ -e "$W/prom/autodeploy_gate.prom" ] && echo yes || echo no)" "0|no"
g_setup; printf '{"profile":"TESTP","rev":"%s","lock_sha":"%s","ts":1,"status":"ok"}\n' "$D0" "$L0" >"$W/logs/last-deploy.json"
ok "unchanged lock: exit 0" "$(run)" 0
ok "unchanged lock: would pass" "$(gate)" "lock gate (log): would pass — lock unchanged (${L0:0:8})"
ok "unchanged lock: metric 0" "$(gate_metric)" 0
g_setup; touch "$W/index_down"; export AUTODEPLOY_REQUIRE_FARM=0
ok "index unreachable: the deploy goes on (log mode)" "$(run)|$(cur)" "0|sys-B"
ok "index unreachable: would hold (fail closed)" "$(gate)" "lock gate (log): would hold — farm index unreachable (fail closed)"
ok "index unreachable: metric 1" "$(gate_metric)" 1
g_setup
ok "no record: exit 0" "$(run)" 0
ok "no record: would hold" "$(gate)" "lock gate (log): would hold — no rollout record in the farm index (fail closed)"
g_setup; rollout "{'lock_sha':'0123456789abcdef','mode':'weekly','state':'rolling','first_seen':1,'rings':{}}"; run >/dev/null
ok "record for another lock: would hold" "$(gate)" "lock gate (log): would hold — the rollout record describes lock 01234567, main has ${L0:0:8}"
ok "log mode decides at once: no polling" "$(cnt "$W/out" 'gate: waiting')|$(grep -cx 30 "$W/slept" 2>/dev/null || true)" "0|0"
other() { rollout "{'lock_sha':'0123456789abcdef','mode':'weekly','state':'rolling','first_seen':1,'rings':{}}"; }
g_setup; export AUTODEPLOY_LOCK_GATE=enforce; rec_for confirmed; cp "$W/index.json" "$W/index_next.json"; other; echo 3 >"$W/swap_after"; run >/dev/null
ok "enforce: one line before polling" "$(cnt "$W/out" "gate: waiting up to 2400s for the farm to publish the record for lock ${L0:0:8}")" 1
ok "enforce: the record appears after 3 polls → pass" "$(cnt "$W/out" "lock gate (enforce): pass — lock ${L0:0:8}: rings VPS_PROD ok, 1.0 h old (index polled 90s)")" 1
g_setup; export AUTODEPLOY_LOCK_GATE=enforce AUTODEPLOY_FARM_WAIT_MAX=120; other
python3 -c 'import json,sys;f=sys.argv[1];d=json.load(open(f));d["profiles"]["TESTP"]["rev"]=sys.argv[2];json.dump(d,open(f,"w"))' "$W/index.json" "$D0"   # the farm has not built main yet
ok "enforce, never appears: held after the budget, no farm wait after it" "$(run)|$(cnt "$W/out" '(index polled 120s)')|$(grep -cx 30 "$W/slept")|$(cnt "$W/notify" 'farm has not built')|$(cnt "$W/notify" 'held by the gate')" "75|1|4|0|1"
rev_rec() { rollout "{'lock_sha':'$L0','mode':'revert','state':'done','prev_state':'${3-done}','first_seen':$NOW,'rings':{},'prev_lock_sha':'$1'$([ -n "${2:-}" ] && echo ",'reverted':{'lock':'$2'}")}"; }
g_setup; rev_rec y x; run >/dev/null
ok "revert record, this node runs the reverted lock: would hold" "$(gate)" "lock gate (log): would hold — main reverted lock x to ${L0:0:8}; this node runs x and keeps it (--accept-lock ${L0:0:12} takes it back)"
g_setup; rec_for pending; run >/dev/null
ok "ring pending: would hold" "$(gate)" "lock gate (log): would hold — ring VPS_PROD is pending for lock ${L0:0:8}"
ok "ring pending: the deploy still happened" "$(cur)" sys-B
g_setup; rec_for deployed; run >/dev/null
ok "ring deployed, scheduled: would hold" "$(gate)" "lock gate (log): would hold — ring VPS_PROD is deployed for lock ${L0:0:8}"
g_setup; rec_for deployed; AUTODEPLOY_FORCE=1 run >/dev/null
ok "ring deployed, forced: would pass" "$(gate)" "lock gate (log): would pass — lock ${L0:0:8}: rings VPS_PROD ok, 1.0 h old"
g_setup; rec_for confirmed; run >/dev/null
ok "ring confirmed: would pass, metric 0" "$(gate)|$(gate_metric)" "lock gate (log): would pass — lock ${L0:0:8}: rings VPS_PROD ok, 1.0 h old|0"
g_setup; rec_for n/a; run >/dev/null
ok "ring n/a: would pass" "$(cnt "$W/out" 'would pass')" 1
g_setup; rollout "{'lock_sha':'$L0','mode':'human','state':'done','first_seen':$NOW,'rings':{}}"; run >/dev/null
ok "record done (bootstrap): would pass" "$(gate)" "lock gate (log): would pass — lock ${L0:0:8}: rollout done, 0.0 h old"
g_setup; export AUTODEPLOY_LOCK_MIN_AGE_HOURS=44; rec_for confirmed weekly rolling 36000; AUTODEPLOY_LAPTOP=1 run >/dev/null
ok "laptop, lock 10 h old < 44 h: would hold" "$(gate)" "lock gate (log): would hold — lock ${L0:0:8} first seen 10.0 h ago (< 44 h)"
ok "laptop: deployed anyway (log mode)" "$(cur)" sys-B
g_setup; export AUTODEPLOY_LOCK_MIN_AGE_HOURS=44; rec_for confirmed weekly rolling 180000; AUTODEPLOY_LAPTOP=1 run >/dev/null
ok "laptop, lock 50 h old: would pass" "$(cnt "$W/out" 'would pass — lock')" 1
g_setup; export AUTODEPLOY_LOCK_MIN_AGE_HOURS=44; rec_for confirmed weekly rolling 36000; AUTODEPLOY_LAPTOP=1 AUTODEPLOY_FORCE=1 run >/dev/null
ok "laptop forced: no minimum age" "$(cnt "$W/out" 'would pass — lock')" 1

echo "== enforce: the lock gate holds (AINF-637 phase 7)"
held_metric() { grep '^nixos_autodeploy_lock_gate_held' "$W/prom/autodeploy_gate.prom" 2>/dev/null | cut -d' ' -f2; }
head_of() { git -C "$W/checkout" rev-parse HEAD; }
e_setup() { g_setup; export AUTODEPLOY_LOCK_GATE=enforce; }
e_setup; rec_for pending
ok "ring pending: exit 75, still on sys-A" "$(run)|$(cur)|$(prof)" "75|sys-A|sys-A"
ok "the log says hold, not would" "$(gate)" "lock gate (enforce): hold — ring VPS_PROD is pending for lock ${L0:0:8}"
ok "nothing touched: HEAD, last-deploy, no build, no farm wait" "$(head_of)|$(deployed)|$(cnt "$W/calls" ' build ')|$(cnt "$W/out" 'farm:')" "$D0|$D0 ok|0|0"
ok "metrics: held 1, would_hold 1, last status 2 (skipped)" "$(held_metric)|$(gate_metric)|$(grep -c '^nixos_autodeploy_last_status 2' "$W/prom/autodeploy.prom")" "1|1|1"
ok "one Telegram line naming lock and reason" "$(cnt "$W/notify" "send <b>autoSystemDeploy TESTP</b>: lock ${L0:0:8} held by the gate — ring VPS_PROD is pending for lock ${L0:0:8}. It waits; one line per lock.")" 1
ok "no lock phase written for a held lock" "$([ -e "$W/state/lock-status.json" ] && echo yes || echo no)" no
ok "held again (Saturday's run): no second line" "$(run)|$(cnt "$W/notify" 'held by the gate')" "75|1"
rec_for deployed; ok "still held while the ring is only deployed (scheduled)" "$(run)|$(cnt "$W/notify" 'held by the gate')" "75|1"
rec_for confirmed; ok "ring confirmed: pass and deploy" "$(run)|$(cur)|$(held_metric)" "0|sys-B|0"
ok "the deploy wrote the phase" "$(lstat0 'd["phase"]')" deployed
e_setup; rec_for pending; run >/dev/null; push_commit c2 lock; L0=$(git -C "$W/origin.git" rev-parse main:flake.lock); rec_for pending
ok "a new lock held: a new line" "$(run)|$(cnt "$W/notify" 'held by the gate')|$(cnt "$W/notify" "lock ${L0:0:8} held")" "75|2|1"
e_setup; touch "$W/index_down"; export AUTODEPLOY_REQUIRE_FARM=0
ok "index unreachable: held (fail closed), even with --no-farm" "$(run)|$(cur)|$(gate)" "75|sys-A|lock gate (enforce): hold — farm index unreachable (fail closed)"
e_setup; rev_rec y x
ok "revert record, node on the reverted lock: held" "$(run)|$(cur)|$(gate)" "75|sys-A|lock gate (enforce): hold — main reverted lock x to ${L0:0:8}; this node runs x and keeps it (--accept-lock ${L0:0:12} takes it back)"
e_setup; rev_rec x
ok "revert record without 'reverted': prev_lock_sha names the bad lock" "$(run)|$(cur)" "75|sys-A"
e_setup; rev_rec y y
ok "revert record, node two bumps behind (runs x, reverted y): passes, deploys the proven lock" "$(run)|$(cur)|$(cnt "$W/out" "lock gate (enforce): pass — main reverted lock y to ${L0:0:8} (proven); this node moves onto it")" "0|sys-B|1"
e_setup; rev_rec y x; printf '{"profile":"TESTP","rev":"%s","ts":1,"status":"ok"}\n' "$D0" >"$W/logs/last-deploy.json"
ok "revert record, node without a recorded lock: passes" "$(run)|$(cur)" "0|sys-B"
e_setup; rev_rec y y rolling
ok "revert to a lock that was never proven: a LockAfter node holds" "$(run)|$(cur)|$(gate)" "75|sys-A|lock gate (enforce): hold — main reverted lock y to ${L0:0:8}, which was never proven (ring VPS_PROD unknown for it)"
e_setup; rev_rec y y rolling; export AUTODEPLOY_LOCK_AFTER= AUTODEPLOY_LOCK_MIN_AGE_HOURS=26
ok "never proven, no LockAfter but a minimum age: holds until it is old enough" "$(run)|$(cur)|$(cnt "$W/out" 'which was never proven, first seen 0.0 h ago (< 26 h)')" "75|sys-A|1"
e_setup; rev_rec y y rolling; export AUTODEPLOY_LOCK_AFTER=
ok "never proven, the first ring (no LockAfter, no age): passes" "$(run)|$(cur)|$(cnt "$W/out" 'never proven; no ring gates this node')" "0|sys-B|1"
e_setup; rev_rec y y ''
ok "a revert record without prev_state counts as never proven" "$(run)|$(cur)" "75|sys-A"

e_setup; printf '{"profile":"TESTP","rev":"%s","lock_sha":"%s","ts":1,"status":"ok"}\n' "$D0" "$L0" >"$W/logs/last-deploy.json"; rec_for pending
ok "lock unchanged: the gate does not hold a plain commit" "$(run)|$(cur)" "0|sys-B"
e_setup; export AUTODEPLOY_LOCK_MIN_AGE_HOURS=44; rec_for confirmed weekly rolling 36000
ok "laptop, lock 10 h old: held, silent, before the laptop rules" "$(AUTODEPLOY_LAPTOP=1 run)|$(cur)|$(cnt "$W/notify" '')|$(cnt "$W/out" 'laptop:')" "75|sys-A|0|0"
ok "laptop: stamp names the lock, not sent" "$(cut -d' ' -f1,3 "$W/state/gate-held")" "$L0 0"
python3 -c 'import sys,time;l,f,s=open(sys.argv[1]).read().split();open(sys.argv[1],"w").write("%s %d %s\n" % (l,int(time.time())-8*86400,s))' "$W/state/gate-held"
ok "laptop held 8 days: one line" "$(AUTODEPLOY_LAPTOP=1 run)|$(cnt "$W/notify" "lock ${L0:0:8} held by the gate for 8 d")" "75|1"
ok "laptop: no second line" "$(AUTODEPLOY_LAPTOP=1 run)|$(cnt "$W/notify" 'held by the gate')" "75|1"
rec_for confirmed weekly rolling 180000
ok "laptop, lock 50 h old and VPS confirmed: deploys" "$(AUTODEPLOY_LAPTOP=1 run)|$(cur)" "0|sys-B"
e_setup; rec_for deployed
ok "forced, ring deployed: pass (deployed is enough)" "$(AUTODEPLOY_FORCE=1 run)|$(cur)" "0|sys-B"
e_setup; export AUTODEPLOY_LOCK_MIN_AGE_HOURS=44; rec_for confirmed weekly rolling 3600
ok "forced: no minimum age" "$(AUTODEPLOY_FORCE=1 run)|$(cur)" "0|sys-B"
e_setup; rec_for pending
ok "forced, ring pending: held, told with the override" "$(AUTODEPLOY_FORCE=1 run)|$(cur)|$(cnt "$W/notify" "send <b>deploy-now TESTP</b>: HELD by the lock gate — ring VPS_PROD is pending for lock ${L0:0:8}. Override for this node and lock: sudo dotfiles-deploy-now --accept-lock ${L0:0:12}")" "75|sys-A|1"
ok "forced: told every time" "$(AUTODEPLOY_FORCE=1 run)|$(cnt "$W/notify" 'HELD by the lock gate')" "75|2"
ok "--accept-lock on a scheduled run: ignored, held" "$(AUTODEPLOY_ACCEPT_LOCK=${L0:0:8} run)|$(cur)|$(cnt "$W/out" 'does not name main')" "75|sys-A|1"
ok "--accept-lock with 7 digits: not accepted" "$(AUTODEPLOY_FORCE=1 AUTODEPLOY_ACCEPT_LOCK=${L0:0:7} run)|$(cur)" "75|sys-A"
ok "--accept-lock for another lock: not accepted, says so" "$(AUTODEPLOY_FORCE=1 AUTODEPLOY_ACCEPT_LOCK=0123456789 run)|$(cur)|$(cnt "$W/out" "--accept-lock 0123456789 does not name main's lock ${L0:0:12} — not accepted")" "75|sys-A|1"
ok "--accept-lock naming main's lock: deployed" "$(AUTODEPLOY_FORCE=1 AUTODEPLOY_BY=diego AUTODEPLOY_ACCEPT_LOCK=${L0:0:10} run)|$(cur)" "0|sys-B"
ok "accepted: logged and one Telegram line" "$(cnt "$W/out" "lock gate (enforce): pass — accepted by diego with --accept-lock (the gate held: ring VPS_PROD is pending")|$(cnt "$W/notify" "lock ${L0:0:8} ACCEPTED by diego (--accept-lock) — the gate held: ring VPS_PROD is pending")" "1|1"
ok "accepted: no downgrade note for a forward lock" "$(cnt "$W/notify" 'lock downgrade')" 0
e_setup; rev_rec y x
ok "--accept-lock on a reverted lock: deployed, 'lock downgrade' note" "$(AUTODEPLOY_FORCE=1 AUTODEPLOY_ACCEPT_LOCK=${L0} run)|$(cur)|$(grep -c "deploy --status ok .*--note lock downgrade: main's lock was reverted to ${L0:0:8}" "$W/notify")" "0|sys-B|1"
e_setup; rec_for pending; unset AUTODEPLOY_LOCK_GATE
ok "gate off: nothing held" "$(run)|$(cur)" "0|sys-B"
g_setup; rec_for pending
ok "log mode + --accept-lock: deploys (log holds nothing), only 'would be accepted', no Telegram" "$(AUTODEPLOY_FORCE=1 AUTODEPLOY_ACCEPT_LOCK=${L0:0:8} run)|$(cur)|$(gate)|$(cnt "$W/notify" 'ACCEPTED')" "0|sys-B|lock gate (log): would hold — ring VPS_PROD is pending for lock ${L0:0:8}; would be accepted by --accept-lock|0"
e_setup; rec_for pending
ok "dry run, held: exit 75, no Telegram, no stamp" "$(AUTODEPLOY_FORCE=1 AUTODEPLOY_MODE=dry-run run)|$(cnt "$W/notify" '')|$([ -e "$W/state/gate-held" ] && echo stamp || echo none)" "75|0|none"
ok "dry run + --accept-lock: passes to the dry-run stop, no ACCEPTED line" "$(AUTODEPLOY_FORCE=1 AUTODEPLOY_MODE=dry-run AUTODEPLOY_ACCEPT_LOCK=${L0:0:8} run)|$(cnt "$W/out" 'dry-run: would deploy')|$(cnt "$W/notify" '')|$(cur)" "0|1|0|sys-A"

echo "== deploy.sh: --accept-lock is one node, one lock"
dsh() { bash "$here/deploy.sh" "$@" --config "$W/no-such.conf" >"$W/out" 2>&1 </dev/null; echo $?; }
ok "--all: refused" "$(dsh --all --accept-lock 0123abcd)|$(cnt "$W/out" 'needs exactly one --profile')" "1|1"
ok "--group: refused" "$(dsh --group 'VPS' --accept-lock 0123abcd)|$(cnt "$W/out" 'needs exactly one --profile')" "1|1"
ok "two --profile: refused" "$(dsh --profile NAS_PROD --profile VPS_PROD --accept-lock 0123abcd)|$(cnt "$W/out" 'needs exactly one --profile')" "1|1"
ok "no profile (the menu): refused" "$(dsh --accept-lock 0123abcd)|$(cnt "$W/out" 'needs exactly one --profile')" "1|1"
ok "a bad sha: refused" "$(dsh --profile NAS_PROD --accept-lock 'abc;x')|$(cnt "$W/out" 'requires 8-40 hex digits')" "1|1"
ok "one --profile: passes the check (stops later at the missing config)" "$(dsh --profile NAS_PROD --accept-lock 0123abcd)|$(cnt "$W/out" 'needs exactly one')|$(cnt "$W/out" 'Config file not found')" "1|0|1"

echo "== phase: ring phase of this node for main's lock"
lstat() { python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(eval(sys.argv[2]))' "$W/state/lock-status.json" "$1" 2>&1 | tail -1; }
setup; L0=$(git -C "$W/origin.git" rev-parse main:flake.lock); echo "old-unit.service loaded failed failed Old" >"$W/sys_failed"; echo "u.service loaded failed failed U" >"$W/user_failed"
ok "lock changed, green: exit 0" "$(run)" 0
ok "deployed for main's lock, at this rev" "$(lstat '(d["lock_sha"],d["phase"],d["rev"])')" "('$L0', 'deployed', '$H1')"
ok "pre-switch failed units recorded" "$(lstat '(d["pre_failed_system"],d["pre_failed_user"])')" "(['old-unit.service'], ['u.service'])"
ok "own textfile" "$(grep -c "^nixos_autodeploy_lock_phase{profile=\"TESTP\",lock=\"$L0\",phase=\"deployed\"} [0-9]*$" "$W/prom/autodeploy_lock.prom" 2>/dev/null)" 1
setup; L0=$(git -C "$W/origin.git" rev-parse main:flake.lock); printf '{"rev":"%s","lock_sha":"%s","ts":1}\n' "$D0" "$L0" >"$W/logs/last-deploy.json"
ok "lock unchanged, green: exit 0" "$(run)" 0
ok "no phase written, no lock textfile" "$([ -e "$W/state/lock-status.json" ] && echo yes || echo no)|$([ -e "$W/prom/autodeploy_lock.prom" ] && echo yes || echo no)" "no|no"
setup; printf '1\n0\n' >"$W/suite_rcs"; run >/dev/null
ok "rollback: failed" "$(lstat 'd["phase"]')" failed
setup; echo inhibit >"$W/sw"; run >/dev/null
ok "inhibitor: blocked" "$(lstat 'd["phase"]')" blocked
setup; echo init100 >"$W/sw"; run >/dev/null
ok "exit 100: blocked" "$(lstat 'd["phase"]')" blocked
setup; echo noact >"$W/sw"; run >/dev/null
ok "nothing activated: no phase" "$([ -e "$W/state/lock-status.json" ] && echo yes || echo no)" no
setup; printf '2\n' >"$W/suite_rcs"; run >/dev/null
ok "network-degraded: deployed" "$(lstat 'd["phase"]')" deployed
setup; L0=$(git -C "$W/origin.git" rev-parse main:flake.lock); printf '{"lock_sha":"%s","phase":"failed","ts":1}\n' "$L0" >"$W/state/lock-status.json"; run >/dev/null
ok "forward-only: failed stays failed" "$(lstat '(d["phase"],d["ts"])')|$(cnt "$W/out" 'stays failed')" "('failed', 1)|1"
ok "and the textfile says failed" "$(grep -c 'phase="failed"' "$W/prom/autodeploy_lock.prom" 2>/dev/null)" 1
setup; L0=$(git -C "$W/origin.git" rev-parse main:flake.lock); printf '{"lock_sha":"%s","phase":"deployed","ts":5}\n' "$L0" >"$W/state/lock-status.json"; run >/dev/null
ok "forward-only: deployed again keeps the first ts" "$(lstat '(d["phase"],d["ts"])')" "('deployed', 5)"
setup; L0=$(git -C "$W/origin.git" rev-parse main:flake.lock); printf '{"lock_sha":"%s","phase":"blocked","ts":5}\n' "$L0" >"$W/state/lock-status.json"; run >/dev/null
ok "blocked → deployed (boot-mode deploy done)" "$(lstat 'd["phase"]')" deployed
setup; printf '{"lock_sha":"0000","phase":"failed","ts":5}\n' >"$W/state/lock-status.json"; run >/dev/null
ok "another lock's failure does not stick" "$(lstat 'd["phase"]')" deployed

echo "== stateful: closure diff, snapshots, rollback message (AINF-637 phase 4)"
# a saved `nix store diff-closures` of VPS_PROD gens 496 → 533 (2026-12-03), trimmed, with its ANSI size colours
dc_sample() { printf '%b\n' \
    'abseil-cpp: ∅ → 20260817.0, \033[31;1m3.8 MiB\033[0m' \
    'docker: 29.9.2 → 29.9.3, \033[32;1m-496.3 KiB\033[0m' \
    'docker-compose: 5.4.0, 5.6.0 → 5.6.1, 5.8.0, \033[32;1m-12.9 MiB\033[0m' \
    'gitea: 1.27.3 → 28.4.0, \033[32;1m-3.4 MiB\033[0m' \
    'gitea-frontend: 1.27.3 → 28.4.0, \033[31;1m519.6 KiB\033[0m' \
    'grafana: 13.0.12 → 13.0.13, \033[31;1m564.7 KiB\033[0m' \
    'headscale: 0.29.7 → 0.29.8, \033[31;1m8.2 KiB\033[0m' \
    'initrd-linux: 6.18.60 → 6.18.66, \033[32;1m-248.6 KiB\033[0m' \
    'linux: 6.18.60 → 6.18.66, \033[31;1m146.9 KiB\033[0m' \
    'moby: 29.9.2 → 29.9.3, \033[32;1m-2.6 MiB\033[0m' \
    'nix: \033[31;1m17.9 KiB\033[0m' \
    'nixos-system-vps-prod: 26.05.20261102.7dcdd87 → 26.05.20261201.8c5f4a7' >"$W/dc"; }
SF_NOTE="stateful: docker 29.9.2 → 29.9.3; gitea 1.27.3 → 28.4.0; grafana 13.0.12 → 13.0.13; headscale 0.29.7 → 0.29.8; linux 6.18.60 → 6.18.66"
s_setup() { setup; dc_sample; echo hs >"$W/hs.db"; echo gf >"$W/gf.db"
    export AUTODEPLOY_SNAPSHOT_PG="gitea:gitea28 vaultwarden:vaultwarden" AUTODEPLOY_SNAPSHOT_SQLITE="headscale:$W/hs.db grafana:$W/gf.db"; }
sets() { find "$W/snap" -mindepth 1 -maxdepth 1 -type d -name '20*' 2>/dev/null | sort | xargs -r -n1 basename | tr '\n' ' '; }
s_setup
ok "exit 0" "$(run)" 0
ok "diff of the running system against the pre-built one" "$(cnt "$W/calls" "store diff-closures $W/store/sys-A $W/store/sys-B")" 1
ok "one info note with the watched versions only, status stays ok" "$(cnt "$W/notify" 'deploy --status ok')|$(cnt "$W/notify" "--note $SF_NOTE — log:")" "1|1"
set1=$(sets)
ok "one snapshot set" "$(echo "$set1" | wc -w)" 1
ok "changed services dumped, unchanged vaultwarden not" "$(find "$W/snap/${set1% }" -mindepth 1 -printf '%f\n' 2>/dev/null | sort | tr '\n' ' ')" "gitea.pgdump grafana.sqlite3 headscale.sqlite3 "
ok "pg_dump of the gitea database, custom format" "$(cnt "$W/calls" 'pg_dump -Fc gitea28')|$(cnt "$W/calls" 'pg_dump -Fc vaultwarden')" "1|0"
ok "sqlite .backup of the live file" "$(cat "$W/snap/${set1% }/headscale.sqlite3" 2>/dev/null)" hs
ok "no temp dir left" "$(find "$W/snap" -name '.tmp.*' 2>/dev/null | wc -l)" 0
sn=$(line_of 'snapshot: gitea'); sw=$(line_of 'nixos-rebuild switch (gen')
ok "snapshot before the switch" "$([ -n "$sn" ] && [ -n "$sw" ] && [ "$sn" -lt "$sw" ] && echo yes || echo no)" yes
s_setup; mkdir -p "$W/snap/20200101-000000" "$W/snap/20200102-000000" "$W/snap/20200103-000000" "$W/snap/20200104-000000"; run >/dev/null
ok "newest 3 sets kept" "$(sets | cut -d' ' -f1-2)|$(sets | wc -w)" "20200103-000000 20200104-000000|3"
s_setup; touch "$W/pgdump_fail"
ok "pg_dump fails: exit 0" "$(run)" 0
ok "warn note, deploy kept" "$(cnt "$W/notify" 'deploy --status warn')|$(cnt "$W/notify" 'snapshot of gitea (pg_dump gitea28) failed')|$(cur)" "1|1|sys-B"
s_setup; touch "$W/pgdump_hang"; export AUTODEPLOY_SNAPSHOT_TIMEOUT=2
ok "pg_dump hangs: bounded, deploy goes on" "$(run)|$(cur)|$(cnt "$W/notify" 'snapshot of gitea (pg_dump gitea28) timed out after 2s')" "0|sys-B|1"
unset AUTODEPLOY_SNAPSHOT_TIMEOUT
ok "sqlite3 waits for a writer's lock" "$(cnt "$W/calls" "sqlite3 -cmd .timeout 5000 $W/hs.db")" 1
s_setup; rm "$W/bin/pg_dump"; run >/dev/null
ok "no pg_dump: skipped with a warn note" "$(cnt "$W/notify" 'snapshot of gitea skipped: no pg_dump')|$(cnt "$W/notify" 'deploy --status warn')" "1|1"
s_setup; printf '1\n0\n' >"$W/suite_rcs"
ok "red: exit 1" "$(run)" 1
ok "rollback message names the stateful versions and the snapshot" "$(grep -F 'ROLLED BACK' "$W/notify" | grep -cF "Stateful versions changed (${SF_NOTE#stateful: }): the rollback may not restore those services, snapshot in $W/snap/")" 1
s_setup; printf '%b\n' 'linux: 6.18.60 → 6.18.66, \033[31;1m146.9 KiB\033[0m' >"$W/dc"; printf '1\n0\n' >"$W/suite_rcs"; run >/dev/null
ok "red, kernel only: no snapshot taken" "$(grep -F 'ROLLED BACK' "$W/notify" | grep -cF '(linux 6.18.60 → 6.18.66): the rollback may not restore those services, no snapshot taken')|$(sets | wc -w)" "1|0"
# AINF-702: diff-closures prints removed → added versions per name. VPS gens 546 → 547 (2026-12-12): system-path's
# docker-29.9.3 → 29.10.1, but a second docker-29.9.3 (secnews-root-images) stayed, so it printed "docker: ∅ → 29.10.1".
dc_702() { printf '%b\n' \
    'docker: ∅ → 29.10.1, \033[31;1m189.3 KiB\033[0m' \
    'docker-compose: 5.8.0 → 5.8.1, \033[32;1m-575.6 KiB\033[0m' \
    'docker-containerd: ∅ → 29.10.1' \
    'linux: 6.18.66 → 6.18.67, \033[31;1m59.3 KiB\033[0m' \
    'moby: ∅ → 29.10.1, \033[31;1m1.8 MiB\033[0m' >"$W/dc"
    printf '%s\n' /nix/store/d2jnbgqf1w31h541svamcf1zqbmh69wj-docker-29.9.3 /nix/store/26rlfqna610gbi5kqkh3cygjsappy3yn-docker-29.9.3 \
        /nix/store/fydxzbl51ns1dyyrzhy1rphq4qbjqj9d-docker-containerd-29.9.3 /nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-linux-6.18.66 \
        /nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-linux-6.18.66-modules /nix/store/cccccccccccccccccccccccccccccccc-redis-8.2.1 >"$W/closure-sys-A"
    printf '%s\n' /nix/store/g4ild7qbjmcy0q4189z60cz678r6ghh5-docker-29.10.1 /nix/store/26rlfqna610gbi5kqkh3cygjsappy3yn-docker-29.9.3 \
        /nix/store/fydxzbl51ns1dyyrzhy1rphq4qbjqj9d-docker-containerd-29.9.3 /nix/store/ic40iihxh7vqwcb9b524qw22mqm3lnmx-docker-containerd-29.10.1 \
        /nix/store/dddddddddddddddddddddddddddddddd-linux-6.18.67 /nix/store/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-redis-8.2.1 \
        /nix/store/ffffffffffffffffffffffffffffffff-redis-8.4.0 /nix/store/gggggggggggggggggggggggggggggggg-gitea-28.4.0 \
        /nix/store/hhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhh-gitea-28.4.0-data >"$W/closure-sys-B"; }
s_setup; dc_702
ok "∅ with the name in both closures: exit 0" "$(run)" 0
ok "∅ → the full version sets of both closures (docker kept 29.9.3 beside 29.10.1)" "$(cnt "$W/notify" '--note stateful: docker 29.9.3 → 29.9.3, 29.10.1; linux 6.18.66 → 6.18.67 — log:')" 1
ok "both closures listed once each, only because of the ∅" "$(cnt "$W/calls" "path-info -r $W/store/sys-A")|$(cnt "$W/calls" "path-info -r $W/store/sys-B")" "1|1"
s_setup; dc_702; rm -f "$W/closure-sys-A" "$W/closure-sys-B"; run >/dev/null
ok "listing fails: the diff-closures text, deploy unchanged" "$(cnt "$W/notify" '--note stateful: docker ∅ → 29.10.1; linux 6.18.66 → 6.18.67 — log:')|$(cnt "$W/notify" 'deploy --status ok')|$(cur)" "1|1|sys-B"
s_setup; dc_702; printf '%b\n' 'gitea: ∅ → 28.4.0' 'redis: ∅ → 8.4.0' >"$W/dc"; run >/dev/null
ok "absent from the old closure: a real install keeps ∅; two redis in the new closure: full sets" "$(cnt "$W/notify" '--note stateful: gitea ∅ → 28.4.0; redis 8.2.1 → 8.2.1, 8.4.0 — log:')" 1
ok "and gitea is still snapshotted" "$(find "$W/snap" -name gitea.pgdump 2>/dev/null | wc -l)" 1
ok "two ∅ lines: each closure still listed once (cache)" "$(cnt "$W/calls" "path-info -r $W/store/sys-A")|$(cnt "$W/calls" "path-info -r $W/store/sys-B")" "1|1"
s_setup; dc_702; printf '%b\n' 'linux: ∅ → 9.9' >"$W/dc"
printf '%s\n' /nix/store/llllllllllllllllllllllllllllllll-linux-6.18.67 >"$W/closure-sys-A"; cp "$W/closure-sys-A" "$W/closure-sys-B"; run >/dev/null
ok "equal version sets on both sides: the diff-closures text stays (never a fake no-move)" "$(cnt "$W/notify" '--note stateful: linux ∅ → 9.9 — log:')" 1
s_setup; dc_702; printf '%b\n' 'docker: 29.9.3 → ∅, \033[32;1m-189.3 KiB\033[0m' >"$W/dc"
printf '%s\n' /nix/store/26rlfqna610gbi5kqkh3cygjsappy3yn-docker-29.9.3 /nix/store/g4ild7qbjmcy0q4189z60cz678r6ghh5-docker-29.10.1 >"$W/closure-sys-A"
printf '%s\n' /nix/store/g4ild7qbjmcy0q4189z60cz678r6ghh5-docker-29.10.1 >"$W/closure-sys-B"; run >/dev/null
ok "→ ∅ while another version stays: full sets, not a removal" "$(cnt "$W/notify" '--note stateful: docker 29.9.3, 29.10.1 → 29.10.1 — log:')" 1
s_setup; run >/dev/null
ok "no ∅: closures not listed" "$(cnt "$W/calls" 'path-info')" 0
s_setup; : >"$W/dc"
ok "nothing watched moved: exit 0" "$(run)" 0
ok "no stateful note, no snapshot" "$(cnt "$W/notify" 'stateful:')|$([ -e "$W/snap" ] && echo yes || echo no)" "0|no"

echo "== warnonce: notes once per value"
w_setup() { setup; mkdir -p "$W/pgdata/log"; echo 'on|'"$W/pgdata"'|log' >"$W/pg_settings"; }
w_next() { echo C"$1" >"$W/next_sys"; push_commit "w$1"; }   # a later deploy on the same machine
w_setup; echo 'matrix 2.40 → 2.42, miniflux 2.40 → 2.42' >"$W/pg_drift"
ok "collation drift: exit 0" "$(run)" 0
ok "collation drift: warn note" "$(cnt "$W/notify" 'deploy --status warn')|$(cnt "$W/notify" 'postgresql collation drift: matrix 2.40 → 2.42, miniflux 2.40 → 2.42')" "1|1"
w_next 1; run >/dev/null
ok "same drift: no second note" "$(cnt "$W/notify" 'collation drift')|$(cnt "$W/notify" 'deploy --status ok')" "1|1"
echo 'matrix 2.40 → 2.43' >"$W/pg_drift"; w_next 2; run >/dev/null
ok "drift changed: noted again" "$(cnt "$W/notify" 'collation drift')" 2
w_setup; touch "$W/inactive_postgresql"; echo 'x 1 → 2' >"$W/pg_drift"; run >/dev/null
ok "postgresql not running: not asked" "$(cnt "$W/notify" 'collation drift')" 0
w_setup; echo 0 >"$W/maria_rc"; run >/dev/null
ok "mariadb upgrade needed: warn note" "$(cnt "$W/notify" 'mariadb system tables are behind the server version')" 1
w_next 1; run >/dev/null
ok "same server version: once" "$(cnt "$W/notify" 'mariadb system tables')" 1
echo 11.4.14-MariaDB >"$W/maria_ver"; w_next 2; run >/dev/null
ok "new server version: again" "$(cnt "$W/notify" 'mariadb system tables')" 2
w_setup; echo 1 >"$W/maria_rc"; run >/dev/null
ok "mariadb up to date (exit 1): nothing" "$(cnt "$W/notify" 'mariadb')" 0
w_setup; printf '%b\n' 'gitea: 1.27.3 → 28.4.0, \033[32;1m-3.4 MiB\033[0m' >"$W/dc"
printf '%s\n' '2026/12/02 16:38:31 cmd/migrate.go:31:runMigrate() [I] AppPath: /nix/store/x-gitea-28.4.0/bin/gitea' \
    '2026/12/02 16:38:31 cmd/migrate.go:35:runMigrate() [I] Configuration file: /var/lib/gitea28/custom/conf/app.ini' \
    '2026/12/02 16:38:32 modelmigration/migrations.go:557:Migrate() [I] Migration[351]: Track transfer recipient access grants' \
    '2026/12/02 16:38:32 modelmigration/migrations.go:557:Migrate() [I] Migration[352]: Add token columns to deploy_key' \
    '2026/12/02 16:38:33 routers/init.go:100:GlobalInit() [I] Starting server' \
    '[Error] database "gitea28" has a collation version mismatch' >"$W/journal"
run >/dev/null
ok "changed unit's journal: banner and collation lines dropped, 2 lines, one note" "$(cnt "$W/notify" 'gitea 28.4.0: 2 journal line(s) about migrations since the switch, e.g. 2026/12/02 16:38:32 modelmigration')" 1
w_next 1; run >/dev/null
ok "same version again: no second note" "$(cnt "$W/notify" 'journal line(s)')" 1
w_setup; : >"$W/dc"; printf '%s\n' 'Migration[1]: x' >"$W/journal"; run >/dev/null
ok "unit whose version did not move: journal not read" "$(cnt "$W/notify" 'journal line(s)')" 0
w_setup; printf '[1] WARNING:  database "matrix" has a collation version mismatch\n' >"$W/pgdata/log/postgresql.log"
printf '[2557563] WARNING:  database "matrix" has a collation version mismatch\n[2557564] WARNING:  database "matrix" has a collation version mismatch\n[9] LOG:  checkpoint complete\n' >"$W/pglog_append"
run >/dev/null
ok "postgresql log: lines since the switch only, pid/digits folded → 1 message" "$(cnt "$W/notify" 'postgresql log: 1 new message(s) about migrations/collation since the switch, e.g. WARNING:  database "matrix" has a collation version mismatch')" 1
w_next 1; run >/dev/null
ok "the same message after the next switch: not again" "$(cnt "$W/notify" 'postgresql log:')" 1
printf '[77] ERROR:  relation "x" does not exist in schema "public"\n' >"$W/pglog_append"; w_next 2; run >/dev/null
ok "a new message: noted" "$(cnt "$W/notify" 'postgresql log: 1 new message(s)')" 2
w_setup; printf '[1] WARNING:  database "matrix" has a collation version mismatch\n' >"$W/pgdata/log/postgresql.log"; run >/dev/null
ok "lines written before the switch: nothing" "$(cnt "$W/notify" 'postgresql log')" 0
setup; printf 'WARN: harmonia /nix-cache-info\nWARN: user units of x (a.service)\nALL OK (3 checks)\n' >"$W/suite_out"
ok "suite WARN lines: exit 0" "$(run)" 0
ok "suite WARN lines: notes, status warn" "$(cnt "$W/notify" 'deploy --status warn')|$(cnt "$W/notify" 'check: harmonia /nix-cache-info; check: user units of x (a.service)')" "1|1"
setup; echo "relay" >"$W/pre_up"; push_commit pu lock; run >/dev/null
ok "pre-switch probe before the switch, its result passed to the suite" "$(cnt "$W/suite_calls" 'probe-pre --profile TESTP --probe-pre')|$(cnt "$W/suite_calls" 'pre_up=[relay]')" "1|1"
ok "the probe is kept in lock-status.json for the second pass" "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["pre_up"])' "$W/state/lock-status.json")" "['relay']"
setup; for i in $(seq 1 40); do echo "WARN: check number $i with a fairly long detail text to fill the note (x.service y.service)"; done >"$W/suite_out"; run >/dev/null
nl=$(grep -o -- '--note .*' "$W/notify" | head -1)
ok "long note cut before infra-notify" "$([ "${#nl}" -lt 1700 ] && echo short || echo "long ${#nl}")|$(printf '%s' "$nl" | grep -c '… (cut, see the log) — log: ')" "short|1"
setup; echo "u.service loaded failed failed U" >"$W/user_failed"; run >/dev/null
ok "the suite gets the pre-switch user units (lock unchanged too)" "$(grep -c 'PRE_FAILED_USER=u.service $' "$W/suite_calls")" 1

echo "== suite: post-deploy-check.sh warn reporting and the phase-4 checks"
pdc=${PDC_BODY:-$here/scripts/post-deploy-check.sh}
p_setup() {
    rm -rf "${W:?}"/*; mkdir -p "$W/sbin" "$W/ru/$(id -u)" "$W/booted" "$W/sysprof"; : >"$W/ru/$(id -u)/bus"
    sf() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$W/sbin/$1"; chmod +x "$W/sbin/$1"; }
    sf systemctl 'case "$1" in
  is-active) exit 0 ;;
  --failed) cat "$W/s_failed" 2>/dev/null ;;
  --user) [ -e "$W/s_userdead" ] && exit 1; cat "$W/s_userfailed" 2>/dev/null ;;
  list-units) cat "$W/s_timers" 2>/dev/null ;;
  show) shift; while [ $# -gt 0 ]; do case "$1" in -p) shift 2 ;; -*) shift ;; *) echo "Id=$1"; echo "StateChangeTimestamp=@$(cat "$W/ts_$1" 2>/dev/null)"; echo; shift ;; esac; done ;;
esac; exit 0'
    sf curl 'u=${*: -1}; grep -qxF "$u" "$W/s_down" 2>/dev/null && printf 000 || printf 200'
    sf tailscale '[ -e "$W/s_tsdown" ] && echo "{\"Self\":{\"Online\":false}}" || echo "{\"Self\":{\"Online\":true}}"'
    sf getent 'exit 0'
    sf iptables 'echo "-A INPUT -j nixos-fw"; echo "-A nixos-fw -p tcp -m tcp --dport 22 -j nixos-fw-accept"'
    sf runuser 'shift 3; exec "$@"'
    # compose -f <dir>/docker-compose.yml config|ps …: services from $W/stk/<dir>.all, "service state" lines from $W/stk/<dir>.ps
    sf docker 'case "$*" in *"-H "*restarting*) sed "s/^/root:/" "$W/s_restarting_root" 2>/dev/null ;; *restarting*) cat "$W/s_restarting" 2>/dev/null ;;
  "compose -f "*" config --services") d=$(basename "$(dirname "$3")"); cat "$W/stk/$d.all" 2>/dev/null || exit 1 ;;
  "compose -f "*" ps -a --format "*) d=$(basename "$(dirname "$3")"); cat "$W/stk/$d.ps" 2>/dev/null ;; esac; exit 0'
    sf pgrep '[ -e "$W/s_planedeploy" ]'
    sf zpool 'echo "all pools are healthy"'
    sf zfs 'printf "available\navailable\n"'
    sf ip 'echo "5: bond0    inet 192.168.20.200/24 brd 192.168.20.255 scope global bond0"'
    sf sleep 'exit 0'
    python3 -c 'import json,time,sys;json.dump({"generated":int(time.time())},open(sys.argv[1],"w"))' "$W/farm.json"
    printf 'nix-farm-poll.timer loaded active waiting x\nnix-farm-rollout.timer loaded active waiting x\n' >"$W/s_timers"
    printf '/mnt/a  10.0.0.1(rw)\n/mnt/b  10.0.0.1(rw) 10.0.0.2(rw)\n' >"$W/exports"; printf '/mnt/a\t10.0.0.1(rw)\n/mnt/b\t10.0.0.1(rw)\n/mnt/b\t10.0.0.2(rw)\n' >"$W/etab"
    mkdir -p "$W/km1" "$W/km2"; ln -sfn "$W/km1" "$W/booted/kernel-modules"; ln -sfn "$W/km1" "$W/sysprof/kernel-modules"
}
pd() { # $1 profile, then env assignments; prints the exit code, output in $W/out
    local p=$1; shift
    env PATH="$W/sbin:$REAL_PATH" CHECK_RETRY_SECS=0 DOTFILES_OWNER="$(id -un)" PDC_RUN_USER="$W/ru" PDC_FARM_INDEX="$W/farm.json" \
        PDC_EXPORTS="$W/exports" PDC_ETAB="$W/etab" PDC_HOMELAB_STACKS="$W/stacks" PDC_ROOTFUL_SOCK="$W/docker.sock" PDC_BOOTED_SYSTEM="$W/booted" PDC_SYSTEM_PROFILE="$W/sysprof" \
        PDC_GITEA_SSH_HOST=127.0.0.1 PDC_GITEA_SSH_PORT="$(cat "$W/sshport" 2>/dev/null || echo 1)" "$@" bash "$pdc" --profile "$p" >"$W/out" 2>&1
    echo $?
}
warns() { grep '^WARN: ' "$W/out" | sed 's/^WARN: //' | tr '\n' '|'; }
# a server that speaks first, like Gitea's own ssh server ("SSH-2.0-Go", measured on the VPS 2026-12-03)
ssh_srv() { python3 -c 'import socket,sys
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(("127.0.0.1",0)); s.listen(8)
open(sys.argv[1],"w").write(str(s.getsockname()[1]))
while True:
    c,_=s.accept(); c.sendall(b"SSH-2.0-Go\r\n"); c.close()' "$W/sshport" & SSHPID=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$W/sshport" ] && break; /run/current-system/sw/bin/sleep 0.2 2>/dev/null || command sleep 0.2; done; }
p_setup; ssh_srv
ok "VPS all green: exit 0, no WARN line" "$(pd VPS_PROD)|$(warns)|$(grep -c '^ALL OK' "$W/out")" "0||1"
ok "the new checks ran" "$(grep -cE '^  OK +(vaultwarden /alive|gitea ssh 2223|harmonia /nix-cache-info|infra-bot relay /health|farm timers active|farm index fresh|no container restarting|user units of )' "$W/out")" 8
printf 'http://127.0.0.1:5000/nix-cache-info\n' >"$W/s_down"; echo 'nix-farm-weekly.timer loaded inactive dead x' >>"$W/s_timers"
python3 -c 'import json,time,sys;json.dump({"generated":int(time.time())-1000},open(sys.argv[1],"w"))' "$W/farm.json"
echo app1 >"$W/s_restarting"; printf 'u1.service loaded failed failed U\nu2.service loaded failed failed U\n' >"$W/s_userfailed"; kill "$SSHPID" 2>/dev/null; wait "$SSHPID" 2>/dev/null
ok "warns keep exit 0" "$(pd VPS_PROD PRE_FAILED_USER=u1.service)" 0
ok "one WARN line each, with details" "$(warns)" "user units of $(id -un) (u2.service)|gitea ssh 2223 (no SSH banner on 127.0.0.1:$(cat "$W/sshport"))|harmonia /nix-cache-info|farm timers active (nix-farm-weekly.timer not active)|farm index fresh ($W/farm.json older than 15 min or unreadable)|no container restarting (app1)|"
ok "WARN lines also under --quiet" "$(env PATH="$W/sbin:$REAL_PATH" CHECK_RETRY_SECS=0 DOTFILES_OWNER="$(id -un)" PDC_RUN_USER="$W/ru" PDC_FARM_INDEX="$W/farm.json" PDC_GITEA_SSH_PORT=1 bash "$pdc" --profile VPS_PROD --quiet 2>&1 | grep -c '^WARN: ')" 6
p_setup; echo gpu1 >"$W/s_restarting_root"
ok "rootful daemon not running here: not asked" "$(pd NAS_PROD)|$(warns)" "0|"
touch "$W/docker.sock"; echo app1 >"$W/s_restarting"
ok "rootful daemon too where it runs" "$(pd NAS_PROD)|$(warns)" "0|no container restarting (app1 root:gpu1)|"
p_setup; echo "reboot-ticket.service loaded failed failed R" >"$W/s_failed"
ok "a failed reboot-ticket run (Plane/Prometheus) is not the deploy's" "$(pd NAS_PROD)" 0
echo "other.service loaded failed failed R" >"$W/s_failed"; ok "any other failed unit still is" "$(pd NAS_PROD)" 1
p_setup; touch "$W/s_userdead"; pd LAPTOP_A >/dev/null
ok "user bus that does not answer: warn" "$(warns)" "user units of $(id -un) (user manager of $(id -un) does not answer)|"
p_setup; rm "$W/ru/$(id -u)/bus"; touch "$W/s_userdead"; pd LAPTOP_A >/dev/null
ok "no user manager running: nothing to ask" "$(warns)" ""
p_setup; echo 'http://127.0.0.1:8222/alive' >"$W/s_down"
ok "vaultwarden /alive down: critical" "$(pd VPS_PROD)|$(grep -c '^  FAIL   vaultwarden /alive' "$W/out")" "1|1"
ok "vaultwarden already down before the switch: warn" "$(pd VPS_PROD PRE_UP=relay)|$(warns | tr '|' '\n' | grep -cx 'vaultwarden /alive')" "0|1"
ok "vaultwarden up before the switch: critical" "$(pd VPS_PROD 'PRE_UP=vaultwarden relay')" 1
ok "probe: one line with what answers" "$(env PATH="$W/sbin:$REAL_PATH" DOTFILES_OWNER="$(id -un)" bash "$pdc" --profile VPS_PROD --probe-pre; echo "rc=$?")" "relay
rc=0"
p_setup; echo 'http://100.64.0.6:8765/health' >"$W/s_down"
ok "relay down, tailnet up: critical" "$(pd VPS_PROD)" 1
ok "relay already down before the switch: warn" "$(pd VPS_PROD PRE_UP=vaultwarden)|$(warns | tr '|' '\n' | grep -cx 'infra-bot relay /health')" "0|1"
p_setup; echo 'http://100.64.0.6:8765/health' >"$W/s_down"; touch "$W/s_tsdown"
ok "relay down, tailnet down: degraded (2) + warn" "$(pd VPS_PROD)|$(warns | grep -c 'infra-bot relay')" "2|1"
p_setup; NOW=$(date +%s)
printf 'old.service loaded failed failed O\nnew.service loaded failed failed N\npre.service loaded failed failed P\nmnt-x.mount loaded failed failed M\n' >"$W/s_failed"
echo $((NOW - 7200)) >"$W/ts_old.service"; echo $((NOW - 60)) >"$W/ts_new.service"; echo $((NOW - 60)) >"$W/ts_pre.service"
ok "deploy suite: every failed unit not in the pre-switch set" "$(pd VPS_PROD PRE_FAILED_UNITS=pre.service)|$(grep -c '^  FAIL   no failed units (old.service new.service)' "$W/out")" "1|1"
ok "second pass: only what failed after the deploy" "$(pd VPS_PROD PRE_FAILED_UNITS=pre.service FAILED_SINCE=$((NOW - 3600)))|$(grep -c '^  FAIL   no failed units (new.service)$' "$W/out")" "1|1"
echo $((NOW - 7000)) >"$W/ts_new.service"
ok "second pass: failures older than the deploy pass" "$(pd VPS_PROD PRE_FAILED_UNITS=pre.service FAILED_SINCE=$((NOW - 3600)))" 0
p_setup; printf '/mnt/a\t10.0.0.1(rw)\n' >"$W/etab"
ok "NAS: an export missing is a warn" "$(pd NAS_PROD)|$(warns)" "0|nfs exports (not exported: /mnt/b)|"
p_setup; echo 'nvidia-persistenced.service loaded failed failed NV' >"$W/s_failed"
ok "nvidia unit failed, no modules change pending: critical" "$(pd NAS_PROD)" 1
ln -sfn "$W/km2" "$W/sysprof/kernel-modules"
ok "nvidia unit failed while kernel-modules differ: warn" "$(pd NAS_PROD)|$(warns)" "0|nvidia units failed while a kernel-modules change is pending until the reboot (nvidia-persistenced.service)|"
echo 'other.service loaded failed failed O' >>"$W/s_failed"
ok "another unit still critical" "$(pd NAS_PROD)|$(grep -c '^  FAIL   no failed units (other.service)' "$W/out")" "1|1"

# homelab stacks (2026-12-03: plane-aio/portfolio missing after a reboot, suite ALL OK)
stk_setup() { p_setup; mkdir -p "$W/stk"; printf 'plane\t%s/h/plane\tcrit\nn8n\t%s/h/n8n\twarn\n' "$W" "$W" >"$W/stacks"
    printf 'plane-aio\nplane-mq\n' >"$W/stk/plane.all"; printf 'plane-aio running\nplane-mq running\n' >"$W/stk/plane.ps"; echo n8n >"$W/stk/n8n.all"; echo "n8n running" >"$W/stk/n8n.ps"; }
stk_setup
ok "stacks all running: both checked, exit 0" "$(pd VPS_PROD)|$(grep -cE '^  OK +stack (plane|n8n)$' "$W/out")" "0|2"
echo "plane-mq running" >"$W/stk/plane.ps"
ok "plane-aio missing (a human: PRE_UP unset): critical" "$(pd VPS_PROD)|$(grep -c '^  FAIL   stack plane (not running: plane-aio(missing))' "$W/out")" "1|1"
printf 'plane-aio exited\nplane-mq running\n' >"$W/stk/plane.ps"
ok "plane-aio exited: critical" "$(pd VPS_PROD)|$(grep -c '^  FAIL   stack plane (not running: plane-aio(exited))' "$W/out")" "1|1"
ok "plane already down before the switch: warn" "$(pd VPS_PROD PRE_UP='vaultwarden relay')|$(warns | tr '|' '\n' | grep -cx 'stack plane (not running: plane-aio(exited))')" "0|1"
ok "plane up before the switch: critical" "$(pd VPS_PROD 'PRE_UP=vaultwarden relay stack:plane')" 1
touch "$W/s_planedeploy"
ok "plane-deploy running: warn, never a rollback" "$(pd VPS_PROD 'PRE_UP=vaultwarden relay stack:plane')|$(grep -c 'plane-deploy is running' "$W/out")|$(warns | tr '|' '\n' | grep -c '^stack plane')" "0|1|1"
rm "$W/s_planedeploy"
for st in created restarting; do printf 'plane-aio %s\nplane-mq running\n' "$st" >"$W/stk/plane.ps"
    ok "plane-aio $st (being recreated): warn" "$(pd VPS_PROD 'PRE_UP=vaultwarden relay stack:plane')|$(warns | tr '|' '\n' | grep -cx "stack plane (starting: plane-aio($st))")" "0|1"; done
printf 'plane-aio running\nplane-mq running\n' >"$W/stk/plane.ps"
ok "probe names the critical stacks that run" "$(env PATH="$W/sbin:$REAL_PATH" DOTFILES_OWNER="$(id -un)" PDC_HOMELAB_STACKS="$W/stacks" bash "$pdc" --profile VPS_PROD --probe-pre)" "vaultwarden relay stack:plane"
: >"$W/stk/n8n.ps"
ok "a warn stack down: warn only" "$(pd VPS_PROD)|$(warns | tr '|' '\n' | grep '^stack ')" "0|stack n8n (not running: n8n(missing))"
rm "$W/stk/n8n.all"
ok "compose config failing: warn with the reason" "$(pd VPS_PROD)|$(warns | grep -c 'stack n8n (compose config of')" "0|1"
# real time: the generic budget is 90 s here, a stack that stays down must give up after ~20 s (every other check green)
stk_setup; ssh_srv; echo "plane-mq running" >"$W/stk/plane.ps"; sf sleep 'exec /run/current-system/sw/bin/sleep 1'
t0=$SECONDS; pd VPS_PROD CHECK_RETRY_SECS=90 >/dev/null; el=$((SECONDS - t0)); kill "$SSHPID" 2>/dev/null; wait "$SSHPID" 2>/dev/null
ok "stack checks retry ~20 s, not the generic 90" "$([ "$el" -ge 15 ] && [ "$el" -le 45 ] && echo bounded || echo "took ${el}s")|$(grep -c '^  FAIL   stack plane' "$W/out")" "bounded|1"
sf sleep 'exit 0'; rm -f "$W/stk/n8n.all"
rm "$W/stacks"
ok "no stacks file (other hosts): no stack checks" "$(pd VPS_PROD)|$(grep -c 'stack ' "$W/out")" "0|0"

# 2026-12-14 (VPS 26.05 → 26.11): the unit's PATH runuser was the OLD closure's; against the new /etc/pam.d it fails to dlopen
# pam_unix.so (GLIBC_2.43) → "cannot open session" → every owner check red → false rollback. Here the PATH runuser fails
# that way; $W/cs/sw/bin/runuser is the active system's.
pam_fail='echo "PAM unable to dlopen(/nix/store/x-linux-pam-1.7.3/lib/security/pam_unix.so): /nix/store/y-glibc-2.42/lib/libc.so.6: version GLIBC_2.43 not found (required by pam_unix.so)" >>"$W/pamjournal"; echo "runuser: cannot open session: Module is unknown" >&2; exit 1'
cs_setup() { stk_setup; mkdir -p "$W/cs/sw/bin"; sf runuser "$pam_fail"; sf journalctl 'case "$*" in *SYSLOG_IDENTIFIER=runuser*) cat "$W/pamjournal" 2>/dev/null ;; esac; exit 0'
    printf '#!/usr/bin/env bash\necho "cs-runuser $*" >>"$W/cs_calls"\nshift 3; exec "$@"\n' >"$W/cs/sw/bin/runuser"; chmod +x "$W/cs/sw/bin/runuser"; }
cs_setup
ok "glibc: owner checks go through the active system's runuser → green" "$(pd VPS_PROD PDC_CURRENT_SYSTEM="$W/cs" 'PRE_UP=vaultwarden relay stack:plane')|$(grep -cE '^  OK +(stack plane|rootless containers|no container restarting)$' "$W/out")|$([ -s "$W/cs_calls" ] && echo used)" "0|3|used"
cs_setup
ok "glibc: probe-pre too" "$(env PATH="$W/sbin:$REAL_PATH" DOTFILES_OWNER="$(id -un)" PDC_HOMELAB_STACKS="$W/stacks" PDC_CURRENT_SYSTEM="$W/cs" bash "$pdc" --profile VPS_PROD --probe-pre)" "vaultwarden relay stack:plane"
cs_setup; printf '#!/usr/bin/env bash\n%s\n' "$pam_fail" >"$W/cs/sw/bin/runuser"
ok "harness broken (runuser cannot open a session): exit 0, nothing FAILED" "$(pd VPS_PROD PDC_CURRENT_SYSTEM="$W/cs" 'PRE_UP=vaultwarden relay stack:plane' PRE_CONTAINERS=3)|$(grep -c '^FAILED' "$W/out")" "0|0"
ok "harness broken: one WARN naming runuser's error and libpam's journal line, owner checks 'not judged'" "$(warns | tr '|' '\n' | grep -c '^check harness broken: runuser -u .* fails: runuser: cannot open session: Module is unknown (libpam: .*GLIBC_2.43 not found (required by pam_unix.so)) — owner checks not judged')|$(warns | tr '|' '\n' | grep -cE '^(stack plane|stack n8n|rootless containers|no container restarting|user units of .*) \(not judged: harness broken\)$')|$(grep -c '^  OK     no container restarting$' "$W/out")" "1|4|1"
cs_setup; printf '#!/usr/bin/env bash\necho "runuser: cannot open session: Module is unknown" >&2; exit 1\n' >"$W/cs/sw/bin/runuser"
ok "same stderr, but libpam logged no ABI failure: the active system's PAM is broken → crit owner session" "$(pd VPS_PROD PDC_CURRENT_SYSTEM="$W/cs" 'PRE_UP=vaultwarden relay stack:plane' PRE_CONTAINERS=3)|$(grep -c '^  FAIL   owner session (runuser -u .* fails: runuser: cannot open session: Module is unknown; ' "$W/out")" "1|1"
cs_setup; printf '#!/usr/bin/env bash\nn=$(cat "$W/ru_n" 2>/dev/null || echo 0); echo $((n+1)) >"$W/ru_n"\n[ "$n" -ge 2 ] && { shift 3; exec "$@"; }\necho "runuser: cannot open session: Authentication failure" >&2; exit 1\n' >"$W/cs/sw/bin/runuser"
sf sleep 'echo "$1" >>"$W/slept_pd"; exit 0'
ok "owner session hiccup: the probe retries within CHECK_RETRY_SECS (2 failures, then fine) → green" "$(pd VPS_PROD PDC_CURRENT_SYSTEM="$W/cs" CHECK_RETRY_SECS=3 'PRE_UP=vaultwarden relay stack:plane')|$(grep -c 'owner session' "$W/out")|$(grep -c '^  OK     stack plane$' "$W/out")" "0|0|1"
sf sleep 'exit 0'
cs_setup; printf '#!/usr/bin/env bash\necho "runuser: cannot open session: Authentication failure" >&2; exit 1\n' >"$W/cs/sw/bin/runuser"
ok "the active system's OWN runuser fails without an ABI error (PAM/account really broken): crit owner session" "$(pd VPS_PROD PDC_CURRENT_SYSTEM="$W/cs" 'PRE_UP=vaultwarden relay stack:plane' PRE_CONTAINERS=3)|$(grep -c '^  FAIL   owner session (runuser -u .* fails: runuser: cannot open session: Authentication failure; the active system' "$W/out")|$(grep -c 'check harness broken' "$W/out")" "1|1|0"
cs_setup; rm "$W/cs/sw/bin/runuser"
ok "no runuser in the active system: PATH's (old behaviour), here broken → warn, not red" "$(pd VPS_PROD PDC_CURRENT_SYSTEM="$W/cs" 'PRE_UP=vaultwarden relay stack:plane' PRE_CONTAINERS=3)|$(warns | grep -c 'check harness broken')" "0|1"
cs_setup; printf 'plane-aio exited\nplane-mq running\n' >"$W/stk/plane.ps"
ok "harness fine, a stack really down: still critical" "$(pd VPS_PROD PDC_CURRENT_SYSTEM="$W/cs" 'PRE_UP=vaultwarden relay stack:plane')|$(grep -c '^  FAIL   stack plane (not running: plane-aio(exited))' "$W/out")" "1|1"

echo "== recheck: the second pass (autoSystemDeploy-recheck.sh)"
rbody=${RECHECK_BODY:-$here/scripts/autoSystemDeploy-recheck.sh}
r_setup() { # $1 phase, $2 hours since the deploy; lock L running here
    setup; L=$(git -C "$W/origin.git" rev-parse main:flake.lock)
    printf '{"profile":"TESTP","rev":"%s","lock_sha":"%s","ts":1,"status":"ok"}\n' "$H1" "$L" >"$W/logs/last-deploy.json"
    python3 -c 'import json,sys,time
t=int(time.time())-int(float(sys.argv[3])*3600)
json.dump({"lock_sha":sys.argv[1],"phase":sys.argv[2],"ts":t,"deploy_ts":t,"rev":"r0","pre_failed_system":["old.service"],"pre_failed_user":["u.service"]},open(sys.argv[4],"w"))' "$L" "$1" "$2" "$W/state/lock-status.json"
    DTS=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["deploy_ts"])' "$W/state/lock-status.json")
    export AUTODEPLOY_RECHECK_AFTER_HOURS=4 AUTODEPLOY_SUITE="$W/checkout/scripts/post-deploy-check.sh"
}
recheck() { bash "$rbody" "$W/checkout" >"$W/out" 2>&1; echo $?; }
ran() { cnt "$W/suite_calls" 'suite '; }
r_setup deployed 5
rm "$W/state/lock-status.json"
ok "no phase file: exit 0, no suite" "$(recheck)|$(ran)" "0|0"
r_setup deployed 1
ok "deployed 1 h ago (< 4 h): not yet" "$(recheck)|$(ran)|$(lstat 'd["phase"]')" "0|0|deployed"
r_setup deployed 5
ok "deployed 5 h ago: exit 0" "$(recheck)" 0
ok "suite ran once, under a sleep inhibitor" "$(ran)|$(grep -c 'systemd-inhibit --what=sleep' "$W/calls")" "1|1"
ok "suite got the pre-switch sets and the deploy time" "$(grep -c "env FAILED_SINCE=$DTS PRE_FAILED_UNITS=old.service PRE_FAILED_USER=u.service" "$W/suite_calls")" 1
ok "green → confirmed, deploy facts kept" "$(lstat '(d["phase"],d["deploy_ts"],d["rev"],d["pre_failed_system"])')" "('confirmed', $DTS, 'r0', ['old.service'])"
ok "textfile confirmed, recheck metric green" "$(grep -c "phase=\"confirmed\"" "$W/prom/autodeploy_lock.prom")|$(grep '^nixos_autodeploy_recheck_result' "$W/prom/autodeploy_recheck.prom" | cut -d' ' -f2)" "1|1"
ok "green: no Telegram" "$(cnt "$W/notify" '')" 0
ok "confirmed: the next hour does nothing" "$(recheck)|$(ran)" "0|1"
r_setup deployed 5; printf '1\n1\n0\n' >"$W/suite_rcs"; printf '  OK     sshd\n  FAIL   no failed units (x.service)\n  FAIL   vaultwarden /alive\nFAILED: no failed units (x.service) vaultwarden /alive\n' >"$W/suite_out"
ok "red: exit 0 (never a rollback)" "$(recheck)|$(cur)|$(prof)" "0|sys-A|sys-A"
ok "red → suspect, one Telegram line with the failing checks" "$(lstat 'd["phase"]')|$(cnt "$W/notify" "send <b>second pass TESTP</b>: lock ${L:0:8} SUSPECT — no failed units (x.service); vaultwarden /alive. No rollback")" "suspect|1"
ok "suspect keeps the deploy time" "$(lstat 'd["deploy_ts"]')" "$DTS"
ok "red again an hour later: retried, no second line" "$(recheck)|$(ran)|$(cnt "$W/notify" 'SUSPECT')|$(lstat 'd["phase"]')" "0|2|1|suspect"
: >"$W/suite_out"
ok "green later: confirmed + one 'green again' line" "$(recheck)|$(lstat 'd["phase"]')|$(cnt "$W/notify" "lock ${L:0:8} green again — confirmed")|$([ -e "$W/state/recheck-suspect" ] && echo yes || echo no)" "0|confirmed|1|no"
r_setup deployed 5; echo 2 >"$W/suite_rcs"
ok "network degraded: nothing decided" "$(recheck)|$(lstat 'd["phase"]')|$(cnt "$W/notify" '')" "0|deployed|0"
r_setup suspect 0.1
ok "suspect is retried without the N-hour wait" "$(recheck)|$(ran)|$(lstat 'd["phase"]')" "0|1|confirmed"
r_setup failed 9
ok "failed: no second pass" "$(recheck)|$(ran)" "0|0"
r_setup blocked 9
ok "blocked: no second pass" "$(recheck)|$(ran)" "0|0"
r_setup deployed 5; printf '{"lock_sha":"other"}\n' >"$W/logs/last-deploy.json"
ok "another lock runs here: nothing" "$(recheck)|$(ran)|$(lstat 'd["phase"]')" "0|0|deployed"
r_setup deployed 5; export AUTODEPLOY_RECHECK_WINDOW=16:30-22:30
ok "window: 22:40 is outside" "$(AUTODEPLOY_CLOCK_HM=2240 recheck)|$(ran)" "0|0"
ok "window: 09:05 is outside" "$(AUTODEPLOY_CLOCK_HM=0905 recheck)|$(ran)" "0|0"
ok "window: 16:30 is inside" "$(AUTODEPLOY_CLOCK_HM=1630 recheck)|$(ran)|$(lstat 'd["phase"]')" "0|1|confirmed"
unset AUTODEPLOY_RECHECK_WINDOW
r_setup deployed 5; echo "$$ install.sh 1" >"$W/checkout/.git/deploy.lock"
ok "a deploy holds the checkout: skipped" "$(recheck)|$(ran)" "0|0"
rm -f "$W/checkout/.git/deploy.lock"; echo activating >"$W/state_autoSystemDeploy.service"
ok "autoSystemDeploy running: skipped" "$(recheck)|$(ran)" "0|0"
r_setup deployed 5; echo OLD >"$W/suite_switch"; echo 1 >"$W/suite_rcs"
ok "the system changed during the pass: result dropped" "$(recheck)|$(ran)|$(lstat 'd["phase"]')|$(cnt "$W/notify" '')" "0|1|deployed|0"
r_setup deployed 5; echo 1 >"$W/suite_rcs"; printf '#!/bin/sh\necho "lock phase $5 for $4 refused: the record is for lock other"\n' >"$W/lp_refuse"
ok "red but the phase write refused: no Telegram, no stamp" "$(AUTODEPLOY_LOCK_PHASE_PY="$W/lp_refuse" recheck)|$(cnt "$W/notify" '')|$([ -e "$W/state/recheck-suspect" ] && echo yes || echo no)|$(cnt "$W/out" 'refused')" "0|0|no|1"
echo 1 >"$W/suite_rcs"; recheck >/dev/null; : >"$W/suite_out"
ok "green again but the confirmed write refused: no 'green again' line" "$(AUTODEPLOY_LOCK_PHASE_PY="$W/lp_refuse" recheck)|$(cnt "$W/notify" 'green again')|$([ -e "$W/state/recheck-suspect" ] && echo yes || echo no)" "0|0|yes"
r_setup deployed 5; recheck >/dev/null
ok "a record without pre_up: the suite gets PRE_UP unset (crit)" "$(cnt "$W/suite_calls" 'pre_up=[unset]')" 1
r_setup deployed 5; python3 -c 'import json,sys;f=sys.argv[1];d=json.load(open(f));d["pre_up"]=["vaultwarden","relay"];json.dump(d,open(f,"w"))' "$W/state/lock-status.json"; recheck >/dev/null
ok "the deploy's pre_up reaches the second pass" "$(cnt "$W/suite_calls" 'pre_up=[vaultwarden relay]')" 1
r_setup deployed 5; python3 -c 'import json,sys;f=sys.argv[1];d=json.load(open(f));d["pre_up"]=[];json.dump(d,open(f,"w"))' "$W/state/lock-status.json"; recheck >/dev/null
ok "an empty pre_up (nothing was up) stays set, empty" "$(cnt "$W/suite_calls" 'pre_up=[]')" 1
r_setup deployed 5; python3 -c 'import json,sys;f=sys.argv[1];d=json.load(open(f));d["pre_up"]=["relay"];json.dump(d,open(f,"w"))' "$W/state/lock-status.json"; recheck >/dev/null
ok "confirmed keeps pre_up" "$(lstat '(d["phase"],d["pre_up"])')" "('confirmed', ['relay'])"
r_setup deployed 5; unset AUTODEPLOY_RECHECK_AFTER_HOURS
ok "flag off (no hours): nothing" "$(recheck)|$(ran)" "0|0"

echo "== decrypted source copies are deleted on the way out (VPS 2026-12-08)"
src_mk() { mkdir -p "$W/nixstore/aaa-source/secrets" "$W/nixstore/bbb-source"; echo x >"$W/nixstore/aaa-source/secrets/domains.nix"; }
alive() { [ -e "$W/nixstore/aaa-source" ] && echo alive || echo gone; }
setup; src_mk
ok "deploy: copy deleted, the -source without secrets kept, exit unchanged" "$(run)|$(alive)|$([ -e "$W/nixstore/bbb-source" ] && echo kept)" "0|gone|kept"
setup; src_mk; echo buildfail >"$W/sw"
ok "failed build: deleted too, exit 1 kept" "$(run)|$(alive)" "1|gone"
setup; src_mk; touch "$W/del_fail"
ok "still alive (the farm holds it): one log line, exit 0 kept" "$(run)|$(alive)|$(cnt "$W/out" 'decrypted source copy still alive: '"$W"'/nixstore/aaa-source')" "0|alive|1"
setup; src_mk; run >/dev/null; src_mk; : >"$W/calls"
ok "a skip before any eval (already deployed) touches nothing" "$(run)|$(alive)|$(cnt "$W/calls" 'store delete')" "0|alive|0"

setup; src_mk
ok "AUTODEPLOY_DROP_SOURCES=0 (no sweep, keep-derivations on): nothing deleted, nothing logged" "$(AUTODEPLOY_DROP_SOURCES=0 run)|$(alive)|$(cnt "$W/calls" 'store delete')|$(cnt "$W/out" 'still alive')" "0|alive|0|0"

echo "== glibc: after the switch, runuser of the ACTIVE system (VPS 2026-12-14, 26.05 → 26.11)"
# Each fake system's sw/bin/runuser works only while that system is active (its glibc vs the active /etc/pam.d's pam_unix.so);
# the PATH runuser is the unit's, i.e. the closure that started the deploy (sys-A): it fails once another system is active.
ru_stub() { # $1 = system name or "path"; $2 = file. libpam's dlopen/GLIBC line goes to the journal ($W/pamjournal), stderr gets runuser's own line only
    printf '#!/usr/bin/env bash\necho "ru-%s $*" >>"$W/ru_calls"\nown=sys-%s\n[ %s = path ] && own=sys-A\n[ -e "$W/pam_broken" ] && [ "$(basename "$(readlink -f "$W/run/current-system")")" != sys-A ] && own=none\nif [ "$(basename "$(readlink -f "$W/run/current-system")")" != "$own" ]; then echo "PAM unable to dlopen(pam_unix.so): version GLIBC_2.43 not found" >>"$W/pamjournal"; echo "runuser: cannot open session: Module is unknown" >&2; exit 1; fi\nshift 3; exec "$@"\n' "$1" "$1" "$1" >"$2"; chmod +x "$2"; }
g_setup() { setup; for x in A B; do mkdir -p "$W/store/sys-$x/sw/bin"; ru_stub "$x" "$W/store/sys-$x/sw/bin/runuser"; done; ru_stub path "$W/bin/runuser"; }
g_setup
ok "green: exit 0, sys-B" "$(run)|$(cur)" "0|sys-B"
ok "home-manager ran as the owner through sys-B's runuser" "$(grep -c '^ru-B -u .* -- .*home-manager switch' "$W/ru_calls")|$(cnt "$W/calls" 'hm switch')|$(cnt "$W/notify" 'home-manager switch exited')" "1|1|0"
ok "no PAM failure, last-deploy.json written after the switch, lock released" "$(cnt "$W/out" 'cannot open session')|$(deployed)|$([ -e "$W/checkout/.git/deploy.lock" ] && echo held || echo released)" "0|$H1 ok|released"
ok "the unit's PATH runuser never called" "$(grep -c '^ru-path' "$W/ru_calls")" 0
g_setup; printf '1\n0\n' >"$W/suite_rcs"
ok "red → rollback: back on sys-A, whose runuser releases the lock" "$(run)|$(cur)|$([ -e "$W/checkout/.git/deploy.lock" ] && echo held || echo released)|$(cnt "$W/out" 'cannot open session')" "1|sys-A|released|0"
# the new generation's own suite (suite_of), the real post-deploy-check.sh, judging with the active system's runuser
g_suite() { g_setup; mkdir -p "$W/store/sys-B/sw/share/dotfiles-deploy" "$W/h/web"; cp "$pdc" "$W/store/sys-B/sw/share/dotfiles-deploy/post-deploy-check.sh"
    printf 'web\t%s/h/web\tcrit\n' "$W" >"$W/stacks"; echo running >"$W/web_state"
    fake docker 'case "$*" in *"config --services"*) echo web ;; *"ps -a --format"*) echo "web $(cat "$W/web_state")" ;; esac; exit 0'
    fake tailscale 'echo "{\"Self\":{\"Online\":true}}"'; }
grun() { PDC_CURRENT_SYSTEM="$W/run/current-system" PDC_HOMELAB_STACKS="$W/stacks" PDC_RUN_USER="$W/nouser" CHECK_RETRY_SECS=0 STACK_RETRY_SECS=0 run; }
g_suite
ok "real suite, harness fine: green, the crit stack judged OK" "$(grun)|$(cur)|$(grep -c '^  OK     stack web$' "$W/out")|$(cnt "$W/notify" 'deploy --status rollback')" "0|sys-B|1|0"
g_suite; touch "$W/pam_broken"
ok "real suite, runuser cannot open a session at all: NO rollback, sys-B kept, no cooldown" "$(grun)|$(cur)|$(cnt "$W/notify" 'deploy --status rollback')|$(cooldown)" "0|sys-B|0|no"
ok "harness broken: warn status with the harness note; stack not judged" "$(cnt "$W/notify" 'deploy --status warn')|$(cnt "$W/notify" 'check: check harness broken: runuser -u')|$(cnt "$W/out" '  WARN   stack web (not judged: harness broken)')|$(cnt "$W/out" '  FAIL ')" "1|1|1|0"
g_suite; fake docker 'case "$*" in *"config --services"*) echo web ;; *"ps -a --format"*) [ "$(basename "$(readlink -f "$W/run/current-system")")" = sys-A ] && echo "web running" || echo "web exited" ;; esac; exit 0'
ok "real suite, harness fine, the stack really died with the switch: rollback" "$(grun)|$(cur)|$(grep -c '^  FAIL   stack web (not running: web(exited))' "$W/out")" "1|sys-A|1"

echo "passed $pass, failed $fail"
[ "$fail" = 0 ]
