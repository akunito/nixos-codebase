#!/usr/bin/env bash
# reboot-signal.sh — does this node need a reboot? (AINF-637 phase 5, docs/akunito/plans/lock-rollout.md §5)
#   reboot-signal.sh prom   → Prometheus textfile lines (host-health-metrics appends them to host_health.prom, every minute)
#   reboot-signal.sh note   → one line for the deploy note, or nothing (autoSystemDeploy, after a green switch)
# The booted system against the system PROFILE (the next boot's default), not /run/current-system: after a fallback boot
# from the menu both /run links are the old system while the default entry is still the new one, and a `-b` deploy
# moves only the profile. kernel / kernel-modules / kernel-params differ → reboot required; initrd or firmware alone →
# note only (measured 2026-12-03: every kernel bump on NAS 150-163 and VPS 496-534 moved kernel+modules+initrd
# together, no initrd- or firmware-only generation). Rootless dockerd running a binary other than the configured one →
# docker-restart (autoSystemDeploy never restarts it: a restart bounces every container, a human schedules it).
# A `blocked` lock phase (switch inhibitor, lock-status.json) is reported until the phase moves on: the `install.sh` run
# WITHOUT -b after the reboot writes `deployed` (write_lock_phase); `install.sh -b` exits before both the phase and
# last-deploy.json. Fallback when that phase write failed (sudo timed out): last-deploy.json names the lock, was written
# after this boot, and the RUNNING system is the profile's (a switch the inhibitor refused leaves the profile on the new
# system while /run/current-system stays the old one).
# nixos_reboot_state carries everything the reconciler (scripts/reboot-ticket.py on the VPS) needs in one series whose
# value is the write time, so last_over_time() over the NAS's sleep keeps it and the value says how fresh it is.
# Overridable for scripts/tests/reboot-ticket-test.sh: REBOOT_BOOTED, REBOOT_CURRENT, REBOOT_PROFILE, REBOOT_PROFILE_NAME, REBOOT_BTIME,
# REBOOT_NOW, REBOOT_DOCKERD_PKG (configured rootless docker package; empty = no rootless docker), REBOOT_DOCKER_USER,
# REBOOT_DOCKERD_EXE (running dockerd path), REBOOT_LOCK_STATUS, REBOOT_LAST_DEPLOY, REBOOT_STORE.
set -u
B=${REBOOT_BOOTED:-/run/booted-system}
C=${REBOOT_CURRENT:-/run/current-system}
P=${REBOOT_PROFILE:-/nix/var/nix/profiles/system}
mode=${1:-prom}

lnk() { readlink -f "$1" 2>/dev/null; }
kver() { local d; for d in "$1"/kernel-modules/lib/modules/*; do [ -d "$d" ] && { echo "${d##*/}"; return; }; done; echo "?"; }
S=${REBOOT_STORE:-/nix/store}
store_dir() { local p=${1% (deleted)} r; r=${p#"$S"/}; [ "$r" != "$p" ] && echo "$S/${r%%/*}"; }
lab() { printf '%s' "$1" | tr -d '"\\\n'; }
short() { local b=${1##*/}; [ -n "$b" ] && echo "${b#*-}@${b:0:8}"; } # moby-29.9.3@55ajv66j: same version, other build stays visible

reasons=""; pending=""
[ "$(lnk "$B/kernel")" = "$(lnk "$P/kernel")" ] || reasons+=",kernel"
[ "$(lnk "$B/kernel-modules")" = "$(lnk "$P/kernel-modules")" ] || reasons+=",modules"
cmp -s "$B/kernel-params" "$P/kernel-params" || reasons+=",params"
[ "$(lnk "$B/initrd")" = "$(lnk "$P/initrd")" ] || pending+=",initrd"
[ "$(lnk "$B/firmware")" = "$(lnk "$P/firmware")" ] || pending+=",firmware"
bk=$(kver "$B"); ck=$(kver "$P")

drun=""; dcfg=""
if [ -n "${REBOOT_DOCKERD_PKG-}" ]; then
    dcfg=$(store_dir "$(lnk "$REBOOT_DOCKERD_PKG/bin/dockerd")")
    if [ -n "${REBOOT_DOCKERD_EXE+x}" ]; then exe=$REBOOT_DOCKERD_EXE
    else
        pid=$(pgrep -u "${REBOOT_DOCKER_USER:-root}" -x dockerd 2>/dev/null | head -1)
        exe=""; [ -n "$pid" ] && exe=$(readlink "/proc/$pid/exe" 2>/dev/null)
    fi
    drun=$(store_dir "$exe")
    # no running daemon is host_docker_daemon_up's alert, not a restart to schedule
    [ -n "$drun" ] && [ -n "$dcfg" ] && [ "$drun" != "$dcfg" ] && reasons+=",docker-restart"
fi
reasons=${reasons#,}; pending=${pending#,}

if [ "$mode" = note ]; then
    out=""
    if [ -n "$reasons" ]; then
        what=""
        [[ ",$reasons," == *,kernel,* || ",$reasons," == *,modules,* ]] && what="kernel $bk → $ck$([[ ",$reasons," == *,kernel,* ]] || echo " (modules rebuilt)")"
        [[ ",$reasons," == *,params,* ]] && what+="${what:+, }kernel params"
        [[ ",$reasons," == *,docker-restart,* ]] && what+="${what:+, }rootless docker restart ($(short "$drun") → $(short "$dcfg"))"
        out="reboot required: $what (Plane ticket after it holds 1 h)"
    elif [ -n "$pending" ]; then
        out="next boot picks up a new ${pending//,/ + } (no reboot needed for it)"
    fi
    [ -z "$out" ] || echo "$out"
    exit 0
fi

now=${REBOOT_NOW:-$(date +%s)}
btime=${REBOOT_BTIME:-$(awk '/^btime /{print $2}' /proc/stat)}
since=$(stat -c %Y "$P" 2>/dev/null || echo 0) # the profile link's own mtime: when the next-boot default last moved
prof=${REBOOT_PROFILE_NAME:-}
blocked=""
LS=${REBOOT_LOCK_STATUS:-/var/lib/auto-deploy/lock-status.json}
if [ -r "$LS" ]; then
    read -r ph lock < <(jq -r '"\(.phase // "-") \(.lock_sha // "-")"' "$LS" 2>/dev/null || echo "- -")
    if [ "$ph" = blocked ] && [ "$lock" != - ]; then
        blocked=$lock
        read -r dl dts < <(jq -r '"\(.lock_sha // "-") \(.ts // 0)"' "${REBOOT_LAST_DEPLOY:-/dev/null}" 2>/dev/null || echo "- 0")
        [ "$dl" = "$lock" ] && [ "${dts%.*}" -gt "${btime:-0}" ] && [ "$(lnk "$C")" = "$(lnk "$P")" ] && blocked=""
    fi
fi
has() { [[ ",$reasons," == *",$1,"* ]] && echo 1 || echo 0; }
echo "# HELP nixos_reboot_required 1 while the next boot (system profile) differs from the booted system in this part"
echo "# TYPE nixos_reboot_required gauge"
for r in kernel modules params; do echo "nixos_reboot_required{reason=\"$r\"} $(has "$r")"; done
[ -z "${REBOOT_DOCKERD_PKG-}" ] || echo "nixos_reboot_required{reason=\"docker-restart\"} $(has docker-restart)"
echo "# HELP nixos_boot_pending 1 while the next boot brings a new initrd/firmware (no reboot needed for it alone)"
echo "# TYPE nixos_boot_pending gauge"
for r in initrd firmware; do echo "nixos_boot_pending{part=\"$r\"} $([[ ",$pending," == *",$r,"* ]] && echo 1 || echo 0)"; done
echo "# HELP nixos_reboot_state Reboot facts for the Plane reconciler; value = write time (freshness)"
echo "# TYPE nixos_reboot_state gauge"
mid=$(lnk "$P/kernel-modules"); mid=${mid#"$S"/}; mid=${mid:0:8}
printf 'nixos_reboot_state{profile="%s",reasons="%s",booted_kernel="%s",configured_kernel="%s",modules_id="%s",docker_running="%s",docker_configured="%s",blocked_lock="%s",boot_time="%s",since="%s"} %s\n' \
    "$(lab "$prof")" "$reasons" "$(lab "$bk")" "$(lab "$ck")" "$(lab "$mid")" "$(lab "$(short "$drun")")" "$(lab "$(short "$dcfg")")" "$(lab "$blocked")" "$btime" "$since" "$now"
