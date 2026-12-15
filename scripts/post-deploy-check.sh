#!/usr/bin/env bash
# post-deploy-check.sh — small, fast (< 2 min) smoke suite run right after a switch (AINF-505 phase 3, v2 §9).
# Prints one line per check; exit 0 = all green, 1 = at least one critical check failed, 2 = network degraded
# (checks that need the tailnet/internet failed while local services are fine → never roll back for that).
#   post-deploy-check.sh [--profile P] [--pre-containers N] [--quiet] [--probe-pre]
# --probe-pre (autoSystemDeploy, before the switch): one attempt at the crit-if-up-before services, prints the keys of the
# ones that answer on one line, exit 0. Passed back as PRE_UP: a service in that list that was already down before the
# switch is a warn after it, not a rollback (the relay disables itself without a tailscale IP while its unit stays
# active). PRE_UP unset (second pass, a human) = crit.
# Checks retry for up to CHECK_RETRY_SECS (default 90) because services restart during the activation.
# Warn-level checks (AINF-637 plan §6-7) never change the exit code: each prints "WARN: <check> (detail)" on stdout, also
# under --quiet; autoSystemDeploy turns those lines into deploy notes (status warn).
# Second pass (autoSystemDeploy-recheck.sh): FAILED_SINCE=<unix ts> counts a failed system unit only if it entered that
# state at or after the deploy; PRE_FAILED_UNITS / PRE_FAILED_USER (units failed before the switch) are ignored.
# PDC_* paths are overridable for scripts/tests/autodeploy-test.sh only.
# shellcheck disable=SC2329 # the check functions run through try "$@"
set -u
PROFILE=${PROFILE:-}
PRE_CONTAINERS=""; QUIET=0; PROBE=0; RETRY=${CHECK_RETRY_SECS:-90}
while [ $# -gt 0 ]; do case "$1" in --profile) PROFILE=$2; shift 2 ;; --pre-containers) PRE_CONTAINERS=$2; shift 2 ;; --quiet) QUIET=1; shift ;; --probe-pre) PROBE=1; shift ;; *) shift ;; esac; done
# by hand: from the checkout, which is its owner's (a link of theirs to anything)
[ -n "$PROFILE" ] || PROFILE=$(timeout 5 head -c 200 "${DOTFILES_DIR:-/home/akunito/.dotfiles}/.active-profile" 2>/dev/null); [[ "$PROFILE" =~ ^[A-Za-z0-9_-]+$ ]] || PROFILE=""
OWNER=${DOTFILES_OWNER:-$(stat -c %U "${DOTFILES_DIR:-/home/akunito/.dotfiles}" 2>/dev/null || echo akunito)}
BOOTED=${PDC_BOOTED_SYSTEM:-/run/booted-system}; SYSPROF=${PDC_SYSTEM_PROFILE:-/nix/var/nix/profiles/system}; RUN_USER=${PDC_RUN_USER:-/run/user}
# runuser of the ACTIVE system, never the caller's PATH: autoSystemDeploy's unit PATH holds the util-linux of the closure that
# started the deploy, and after a switch across a glibc bump that runuser dlopens the new /etc/pam.d's pam_unix.so → "GLIBC_2.43
# not found … runuser: cannot open session" (VPS 2026-12-14, 26.05 → 26.11: every owner check red, false rollback over redis's
# forward-only RDB). /run/current-system is root's; after a rollback it is the old system again, its PAM included.
RUNUSER=${PDC_CURRENT_SYSTEM:-/run/current-system}/sw/bin/runuser; RU_OWN=1; [ -x "$RUNUSER" ] || { RUNUSER=runuser; RU_OWN=0; }
# runuser cannot run anything as the owner → the owner checks (stacks, rootless containers, user units, rootless restarts) are
# not judged, and the probe decides alone (decision 2026-12-14):
#  - harness broken (warn, never a rollback): the runuser is the PATH fallback (not the active system's), or libpam logged an
#    ABI failure (GLIBC_ / dlopen: a module of another closure) for runuser since the probe started. Rolling back across
#    forward-only data migrations (redis RDB 15, DB schemas) costs more than a kept deploy with a loud note.
#  - otherwise (no such log line) the active system's own runuser fails with its own PAM: PAM or the owner account is broken
#    on the new system (logins/sudo likely too) → crit "owner session", a rollback. Retried for the generic budget first, as
#    the owner checks were: a short NSS/account hiccup after the activation must not roll back.
# libpam reports a module it cannot dlopen through pam_syslog (journal: SYSLOG_IDENTIFIER=runuser), NOT on runuser's stderr,
# which says only "runuser: cannot open session: Module is unknown" (incident log: the GLIBC lines came from the unit journal).
HARNESS_ERR=""; HARNESS_KIND=""
pam_abi_since() { # $1 unix ts → prints libpam's first ABI line for runuser since then; 1 = none
    journalctl -q --no-pager -o cat --since "@$1" SYSLOG_IDENTIFIER=runuser 2>/dev/null | grep -m1 -E 'GLIBC_[0-9]|dlopen'; }
harness_probe() { local e t0 abi
    t0=$(date +%s)
    while :; do
        e=$("$RUNUSER" -u "$OWNER" -- true 2>&1) && { HARNESS_ERR=""; HARNESS_KIND=""; return 0; }
        HARNESS_ERR=$(printf '%s\n' "$e" | grep -m1 'cannot open session' || printf '%s\n' "$e" | head -1)
        HARNESS_ERR="runuser -u $OWNER fails: ${HARNESS_ERR:0:200}"
        if [ "$RU_OWN" = 0 ]; then HARNESS_KIND=harness; HARNESS_ERR+=" (PATH runuser: the active system has none)"; return 1; fi
        # the tail of libpam's line holds the reason ("version `GLIBC_2.43' not found (required by …pam_unix.so)")
        # since t0, not this attempt: journald stores the syslog datagram asynchronously, a line can land after our query
        if abi=$(pam_abi_since "$t0"); then [ "${#abi}" -le 200 ] || abi="…${abi: -200}"; HARNESS_KIND=harness; HARNESS_ERR+=" (libpam: $abi)"; return 1; fi
        HARNESS_KIND=session
        [ $(( $(date +%s) - t0 )) -ge "$RETRY" ] && return 1; sleep 5
    done; }
FAILED=(); DEGRADED=(); PASSED=(); WARNED=(); DETAIL=""
line() { [ "$QUIET" = 1 ] || printf '  %-6s %s\n' "$1" "$2"; }
warn() { WARNED+=("$1"); line WARN "$1"; }

# retry a command until it succeeds or the retry budget is spent; a check function may set DETAIL for the report line
try() { local name=$1 kind=$2 t0; shift 2; t0=$(date +%s)
    while :; do
        DETAIL=""
        if "$@" >/dev/null 2>&1; then PASSED+=("$name"); line OK "$name"; return 0; fi
        [ $(( $(date +%s) - t0 )) -ge "$RETRY" ] && break; sleep 5
    done
    name+=${DETAIL:+ ($DETAIL)}
    case "$kind" in net) DEGRADED+=("$name"); line NET "$name" ;; warn) warn "$name" ;; *) FAILED+=("$name"); line FAIL "$name" ;; esac; return 1; }

# a driver bump mismatches userland and the loaded module until the reboot (plan §7): nvidia-* failures are a warn then
modules_pending() { [ "$(readlink -f "$BOOTED/kernel-modules")" != "$(readlink -f "$SYSPROF/kernel-modules")" ]; }
NV_PENDING=""
no_failed_units() {
    # ignore known cosmetic units (OpenRGB device renames, resume toggles, evolution factories)
    # also ignore network mounts (they fail off-tailnet, not because of a deploy) and whatever autoSystemDeploy saw failed before the switch
    local bad
    bad=$(systemctl --failed --no-legend --plain 2>/dev/null | awk -v pre=" ${PRE_FAILED_UNITS:-} " '
        $1 ~ /^(rgb-off|tailscale-lan-toggle|evolution-.*|nvidia-power-limit|nix-farm-(poll|weekly|rollout|candidate)|autoSystemDeploy-recheck|reboot-ticket)\.service$|^mnt-.*\.(auto)?mount$/ {next}
        index(pre, " " $1 " ") {next} {print $1}')
    # second pass: only what failed after the deploy (a unit that failed before it and was never restarted is not the lock's)
    if [ -n "${FAILED_SINCE:-}" ] && [ -n "$bad" ]; then
        local shown
        # shellcheck disable=SC2086 # one unit name per word
        shown=$(systemctl show --timestamp=unix -p Id -p StateChangeTimestamp $bad 2>/dev/null)
        # no answer from systemctl show = no timestamps: count them all rather than none
        [ -z "$shown" ] || bad=$(printf '%s\n' "$shown" | awk -F= -v s="$FAILED_SINCE" '
            function f() { if (id != "" && (t == "" || t + 0 >= s)) print id; id = ""; t = "" }
            /^$/ {f(); next} $1 == "Id" {id = $2} $1 == "StateChangeTimestamp" {t = $2; sub(/^@/, "", t)} END {f()}')
    fi
    NV_PENDING=""
    if [ -n "$bad" ] && modules_pending; then
        NV_PENDING=$(printf '%s\n' "$bad" | awk '/^nvidia-/ {printf "%s ", $1}')
        bad=$(printf '%s\n' "$bad" | awk '!/^nvidia-/')
    fi
    [ -z "$bad" ] || { DETAIL=$(printf '%s\n' "$bad" | tr '\n' ' '); DETAIL=${DETAIL% }; return 1; }
}
# the owner's user manager (plan §7, warn only): failed units that were not failed before the switch
user_units_ok() {
    local uid out
    uid=$(id -u "$OWNER" 2>/dev/null) || return 0
    [ -e "$RUN_USER/$uid/bus" ] || return 0   # no user manager running (nobody logged in, no linger): nothing to ask
    out=$(timeout 10 "$RUNUSER" -u "$OWNER" -- env XDG_RUNTIME_DIR="$RUN_USER/$uid" systemctl --user --failed --no-legend --plain 2>/dev/null) \
        || { DETAIL="user manager of $OWNER does not answer"; return 1; }
    out=$(printf '%s\n' "$out" | awk -v pre=" ${PRE_FAILED_USER:-} " 'NF && !index(pre, " " $1 " ") {printf "%s ", $1}')
    [ -z "$out" ] || { DETAIL=${out% }; return 1; }
}
tailscale_up() { tailscale status --json 2>/dev/null | python3 -c 'import json,sys;d=json.load(sys.stdin);sys.exit(0 if d["Self"].get("Online") else 1)'; }
dns_ok() { getent hosts cache.nixos.org >/dev/null 2>&1 || getent hosts github.com >/dev/null 2>&1; }
containers_ok() { # rootless docker of the owner: at least as many containers as before the switch
    [ -n "$PRE_CONTAINERS" ] || return 0
    local n; n=$("$RUNUSER" -u "$OWNER" -- env DOCKER_HOST="unix:///run/user/$(id -u "$OWNER")/docker.sock" docker ps -q 2>/dev/null | wc -l)
    [ "$n" -ge "$PRE_CONTAINERS" ]; }  # rootless socket explicitly: without DOCKER_HOST runuser reached the rootful daemon
http_ok() { curl -sk -m 8 -o /dev/null -w '%{http_code}' "$1" 2>/dev/null | grep -qE "$2"; }
owner_docker() { "$RUNUSER" -u "$OWNER" -- env DOCKER_HOST="unix:///run/user/$(id -u "$OWNER")/docker.sock" docker "$@"; }
ROOTFUL_SOCK=${PDC_ROOTFUL_SOCK:-/run/docker.sock}
no_restarting() { # a crash loop under restart=always never fails a unit (plan §6); the rootful daemon too where it runs (NAS GPU containers)
    local r=""
    [ -n "$HARNESS_ERR" ] || r=$(owner_docker ps -a --filter status=restarting --format '{{.Names}}' 2>/dev/null | tr '\n' ' ')
    [ -e "$ROOTFUL_SOCK" ] && r+=$(docker -H "unix://$ROOTFUL_SOCK" ps -a --filter status=restarting --format 'root:{{.Names}}' 2>/dev/null | tr '\n' ' ')
    [ -z "$r" ] || { DETAIL=${r% }; return 1; }
}
ssh_banner() { # $1 host $2 port: the server speaks first (Gitea's own ssh server: "SSH-2.0-Go", measured 2026-12-03)
    local l
    # shellcheck disable=SC2016 # expanded by the inner shell
    l=$(timeout 6 "$BASH" -c 'exec 3<>"/dev/tcp/$1/$2" && read -r -t 5 l <&3 && printf %s "$l"' _ "$1" "$2" 2>/dev/null)
    [ "${l#SSH-2.0-}" != "$l" ] || { DETAIL="no SSH banner on $1:$2"; return 1; }
}
FARM_INDEX=${PDC_FARM_INDEX:-/run/nix-farm/index.json}
farm_timers_ok() { # every nix-farm-*.timer the system knows is active (`nix-farm status` always exits 0)
    local t; t=$(systemctl list-units --all --plain --no-legend 'nix-farm-*.timer' 2>/dev/null | awk '$3 != "active" {printf "%s ", $1}')
    [ -z "$t" ] || { DETAIL="${t% } not active"; return 1; }
}
# written every 2 min by the rollout collector, but not while a weekly or lock build holds the farm lock (~35 min)
farm_index_fresh() { python3 -c 'import json,sys,time;sys.exit(0 if time.time()-json.load(open(sys.argv[1]))["generated"]<900 else 1)' "$FARM_INDEX" 2>/dev/null || { DETAIL="$FARM_INDEX older than 15 min or unreadable"; return 1; }; }
# Homelab compose stacks (system/app/homelab-docker.nix writes the list): every service of the stack has a running container.
# Gap measured 2026-12-03: after the 19:51 VPS reboot plane-aio and portfolio-app did not exist and the suite said ALL OK
# (containers_ok only compares a count with the pre-switch one, and nothing ran it at boot).
STACKS_FILE=${PDC_HOMELAB_STACKS:-/etc/homelab-docker/stacks}
# shorter than the generic retry: a container that is missing 20 s after the checks start does not come back by itself,
# and nine stacks × 90 s would stretch the suite past its 2-min budget
STACK_RETRY=${STACK_RETRY_SECS:-$(( RETRY < 20 ? RETRY : 20 ))}
# 0 = every service has a running container; 1 = a service has no container or it exited/died (hard); 3 = only
# created/restarting/paused/removing ones (a plane-deploy or compose recreating it right now: soft, never a rollback)
stack_state() { # $1 = stack dir
    local f=$1/docker-compose.yml all ps s st hard="" soft=""
    all=$(owner_docker compose -f "$f" config --services 2>/dev/null)
    [ -n "$all" ] || { DETAIL="compose config of $f failed"; return 1; }
    ps=$(owner_docker compose -f "$f" ps -a --format '{{.Service}} {{.State}}' 2>/dev/null)
    for s in $all; do
        st=$(awk -v s="$s" '$1 == s {print $2; exit}' <<<"$ps")
        case "$st" in running) ;; ""|exited|dead) hard+=" $s(${st:-missing})" ;; *) soft+=" $s($st)" ;; esac
    done
    DETAIL="${hard:+not running:$hard}${hard:+${soft:+;}}${soft:+ starting:$soft}"; DETAIL=${DETAIL# }
    [ -n "$hard" ] && return 1; [ -n "$soft" ] && return 3; return 0
}
# plane-deploy (system/app/plane-tests.nix: bash <store>-plane-tests-scripts/deploy.sh, or a PLANE_TESTS_DIR checkout; no
# lock file) recreates plane-aio during its run: a stack check then never decides a rollback
plane_deploy_running() { pgrep -f "${PDC_PLANE_DEPLOY_PATTERN:-plane-tests[^ ]*/deploy[.]sh}" >/dev/null 2>&1; }
stack_check() { # $1 name $2 dir $3 crit|warn: hard → $3, soft → warn, retried for STACK_RETRY seconds
    local t0 r n; t0=$(date +%s)
    while :; do
        DETAIL=""; r=0; stack_state "$2" || r=$?
        [ "$r" = 0 ] && { PASSED+=("stack $1"); line OK "stack $1"; return 0; }
        [ $(( $(date +%s) - t0 )) -ge "$STACK_RETRY" ] && break; sleep 5
    done
    n="stack $1${DETAIL:+ ($DETAIL)}"
    if [ "$r" = 1 ] && [ "$3" = crit ]; then FAILED+=("$n"); line FAIL "$n"; else warn "$n"; fi
}
nfs_exports_ok() { # every path in /etc/exports (services.nfs.server.exports) is in exportfs's table (/var/lib/nfs/etab)
    local want m
    want=$(awk '$1 ~ /^\// {print $1}' "${PDC_EXPORTS:-/etc/exports}" 2>/dev/null | sort -u)
    [ -n "$want" ] || { DETAIL="no exports in ${PDC_EXPORTS:-/etc/exports}"; return 1; }
    m=$(cut -f1 "${PDC_ETAB:-/var/lib/nfs/etab}" 2>/dev/null | sort -u | comm -23 <(printf '%s\n' "$want") - | tr '\n' ' ')
    [ -z "$m" ] || { DETAIL="not exported: ${m% }"; return 1; }
}

VW_URL=http://127.0.0.1:8222/alive   # systemSettings.vaultwardenPort
RELAY_URL=http://100.64.0.6:8765/health
pre_up() { [ -z "${PRE_UP+x}" ] || [[ " $PRE_UP " == *" $1 "* ]]; }
if [ "$PROBE" = 1 ]; then
    up=""
    case "$PROFILE" in VPS_PROD) http_ok "$VW_URL" '^200$' && up+="vaultwarden "; http_ok "$RELAY_URL" '^200$' && up+="relay " ;; esac
    # a critical stack already down before the switch is a warn after it, not a rollback (same rule as the services above)
    while IFS=$'\t' read -r sn sd sk; do [ "$sk" = crit ] && stack_state "$sd" >/dev/null 2>&1 && up+="stack:$sn "; done < <(cat "$STACKS_FILE" 2>/dev/null)
    echo "${up% }"; exit 0
fi

line "" "post-deploy checks for $PROFILE"
try "no failed units" crit no_failed_units
if ! harness_probe; then
    if [ "$HARNESS_KIND" = harness ]; then warn "check harness broken: $HARNESS_ERR — owner checks not judged"
    else FAILED+=("owner session ($HARNESS_ERR; the active system's own runuser and PAM: logins/sudo may be broken)"); line FAIL "${FAILED[-1]}"; fi
fi
# $1 name $2 kind, then the check: run normally, or a warn "not judged" while the harness is broken
owner_try() { local n=$1 k=$2; shift 2; if [ -n "$HARNESS_ERR" ]; then warn "$n (not judged: harness broken)"; return 0; fi; try "$n" "$k" "$@"; }
# PRE_UP unset (a human) = crit for the critical stacks, like the other crit-if-up-before checks; the second pass passes the
# deploy's own PRE_UP (lock-status.json pre_up)
PD=0; [ -s "$STACKS_FILE" ] && plane_deploy_running && { PD=1; line "" "plane-deploy is running: stack checks are warn only"; }
while IFS=$'\t' read -r sn sd sk; do
    [ -n "$sn" ] || continue
    [ -z "$HARNESS_ERR" ] || { warn "stack $sn (not judged: harness broken)"; continue; }
    stack_check "$sn" "$sd" "$([ "$sk" = crit ] && [ "$PD" = 0 ] && pre_up "stack:$sn" && echo crit || echo warn)"
done < <(cat "$STACKS_FILE" 2>/dev/null)
[ -z "$NV_PENDING" ] || warn "nvidia units failed while a kernel-modules change is pending until the reboot (${NV_PENDING% })"
# sudo by agent with its own keys (sshAgentSudoOwnKeys): the file has to be one that pam_ssh_agent_auth takes
sudo_keys_ok() {
    local f; f=$(sed -n 's/.*pam_ssh_agent_auth\.so.* file=\([^ ]*\).*/\1/p' /etc/pam.d/sudo 2>/dev/null)
    case "$f" in
        /etc/ssh/sudo_authorized_keys.d/%u) f=${f%\%u}$OWNER ;;
        *sudo_authorized_keys.d*) return 1 ;; # that file and another one
        *) [ ! -e /etc/ssh/sudo-own-keys ]; return ;; # the flag is on, and PAM reads another file or none
    esac
    [ ! -L "$f" ] && [ "$(stat -c '%U %a' "${f%/*}" "$f" 2>/dev/null)" = "root 755"$'\n'"root 444" ] && grep -qE '^(ssh|ecdsa)-' "$f"
}
owner_try "user units of $OWNER" warn user_units_ok
try "sudo keys file" warn sudo_keys_ok
try "sshd" crit systemctl is-active --quiet sshd
try "tailscaled" crit systemctl is-active --quiet tailscaled
try "tailscale online" net tailscale_up
try "dns" net dns_ok
case "$PROFILE" in
  VPS_PROD)
    try "nginx" crit systemctl is-active --quiet nginx
    try "nginx-local https" crit http_ok https://127.0.0.1/ '^(200|301|302|404)$'
    try "headscale" crit systemctl is-active --quiet headscale
    try "headscale /health" crit http_ok http://127.0.0.1:8080/health '^200$'
    try "postgresql" crit systemctl is-active --quiet postgresql
    try "mariadb" crit systemctl is-active --quiet mysql
    try "redis" crit systemctl is-active --quiet redis-homelab
    try "postfix" crit systemctl is-active --quiet postfix
    try "cloudflared" crit systemctl is-active --quiet cloudflared
    try "prometheus" crit http_ok http://127.0.0.1:9090/-/ready '^200$'
    try "grafana" crit http_ok http://127.0.0.1:3002/api/health '^200$'
    try "gitea" crit http_ok http://127.0.0.1:3012/api/healthz '^200$'
    try "vaultwarden /alive" "$(pre_up vaultwarden && echo crit || echo warn)" http_ok "$VW_URL" '^200$'
    try "gitea ssh 2223" warn ssh_banner "${PDC_GITEA_SSH_HOST:-127.0.0.1}" "${PDC_GITEA_SSH_PORT:-2223}"
    try "harmonia /nix-cache-info" warn http_ok http://127.0.0.1:5000/nix-cache-info '^200$'
    # the relay listens on the tailnet address: without the tailnet it cannot be up, and that is the network's fault
    try "infra-bot relay /health" "$(tailscale_up && pre_up relay && echo crit || echo warn)" http_ok "$RELAY_URL" '^200$'
    try "farm timers active" warn farm_timers_ok
    try "farm index fresh" warn farm_index_fresh
    try "fail2ban" crit systemctl is-active --quiet fail2ban
    try "firewall nixos-fw jump" crit sh -c 'iptables -S INPUT | grep -q -- "-j nixos-fw"'
    owner_try "rootless containers" crit containers_ok
    try "no container restarting" warn no_restarting
    try "public vhost via cloudflare" net http_ok https://auth.akunito.com/.well-known/openid-configuration '^200$'
    ;;
  NAS_PROD)
    try "zfs pools healthy" crit sh -c 'zpool status -x | grep -q "all pools are healthy"'
    try "zfs keys loaded" crit sh -c '[ "$(zfs get -H -o value keystatus ssdpool extpool 2>/dev/null | sort -u)" = available ]'
    try "nfs-server" crit systemctl is-active --quiet nfs-server
    try "nfs exports" warn nfs_exports_ok
    owner_try "rootless containers" crit containers_ok
    try "no container restarting" warn no_restarting
    try "node-exporter" crit http_ok http://127.0.0.1:9100/metrics '^200$'
    # network lockout guard (per-interface firewall 2026-10-26): layout-independent, so a rollback's re-check of the old generation still passes
    try "firewall nixos-fw jump" crit sh -c 'iptables -S INPUT | grep -qxF -- "-A INPUT -j nixos-fw"'
    try "firewall ssh 22 accepted" crit sh -c 'iptables -S nixos-fw | grep -qE -- "^-A nixos-fw (-i [a-z0-9.+]+ )?-p tcp -m tcp --dport 22 -j nixos-fw-accept$"'
    try "bond0 has 192.168.20.200" crit sh -c 'ip -4 -o addr show dev bond0 | grep -q "inet 192.168.20.200/"'
    ;;
  DESK|LAPTOP_X13|LAPTOP_A|LAPTOP_YOGA|DESK_A|DESK_W11)
    try "display manager or session" crit sh -c 'systemctl is-active --quiet display-manager || pgrep -x sway >/dev/null || pgrep -x plasmashell >/dev/null'
    owner_try "rootless containers" crit containers_ok
    ;;
esac

# one line per warn, also under --quiet (the caller collects them); never part of the exit code
for w in "${WARNED[@]}"; do echo "WARN: $w"; done
if [ ${#FAILED[@]} -gt 0 ]; then echo "FAILED: ${FAILED[*]}"; exit 1; fi
if [ ${#DEGRADED[@]} -gt 0 ]; then echo "DEGRADED (network): ${DEGRADED[*]}"; exit 2; fi
echo "ALL OK (${#PASSED[@]} checks)"; exit 0
