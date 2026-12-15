#!/usr/bin/env bash
# Tests of scripts/lock-phase.py (the ring-phase writer shared by autoSystemDeploy.sh and install.sh, AINF-637) and of
# install.sh's write_lock_phase, extracted from install.sh and run against a scratch repo with its paths overridden.
#   writer    phase file + textfile; forward-only per lock (failed sticks, blocked → deployed, same phase keeps the first
#             ts); another lock starts over; an unknown phase writes nothing; no textfile dir = state file only
#   install   writes "deployed" only on a node whose autoSystemDeploy unit exists (a leftover state dir is not enough),
#             through `timeout 30 sudo -n` (or -S with the given password; a prompt = skipped with a line), only when the running system is the
#             profile's (-b / refused switch: nothing), only when the lock differs from last-deploy.json or the ring is
#             `blocked` for this very lock (install.sh -b already wrote it to last-deploy.json: the run after the reboot lifts it)
# Not covered: install.sh end to end (sudo, the real switch), the real node-exporter reading the textfile.
# Usage: scripts/tests/lock-phase-test.sh   (exit 0 = all pass)
# shellcheck disable=SC2016,SC2034 # stub bodies expand when they run; variables are read by the eval'd function
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
W=$(mktemp -d "${TMPDIR:-/tmp}/lock-phase-test.XXXXXX"); W=$(cd "$W" && pwd -P)
trap 'rm -rf "$W"' EXIT
pass=0; fail=0
ok() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL $1: got '$2' want '$3'"; fi; }
st() { python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(eval(sys.argv[2]))' "$W/state/lock-status.json" "$1" 2>&1 | tail -1; }
lp() { python3 "$here/scripts/lock-phase.py" "$W/state/lock-status.json" "$W/prom" P "$@"; }

echo "== writer"
rm -rf "${W:?}"/*; mkdir -p "$W/state" "$W/prom"
ok "deployed" "$(lp L1 deployed r1 'a.service' 'u.service')" "lock phase deployed for L1"
ok "fields" "$(st '(d["lock_sha"],d["phase"],d["rev"],d["pre_failed_system"],d["pre_failed_user"])')" "('L1', 'deployed', 'r1', ['a.service'], ['u.service'])"
ok "textfile" "$(grep -c '^nixos_autodeploy_lock_phase{profile="P",lock="L1",phase="deployed"} [0-9]*$' "$W/prom/autodeploy_lock.prom")" 1
T=$(st 'd["ts"]'); sleep 1
ok "same phase again keeps the first ts" "$(lp L1 deployed r2 >/dev/null; st '(d["ts"],d["rev"])')" "($T, 'r1')"
lp L1 failed r3 >/dev/null
ok "failed for the lock" "$(st 'd["phase"]')" failed
ok "failed sticks" "$(lp L1 deployed r4)|$(st 'd["phase"]')" "lock phase stays failed for L1 (forward-only, not deployed)|failed"
ok "another lock starts over" "$(lp L2 blocked r5 >/dev/null; st '(d["lock_sha"],d["phase"])')" "('L2', 'blocked')"
ok "blocked → deployed" "$(lp L2 deployed r6 >/dev/null; st 'd["phase"]')" deployed
ok "unknown phase: nothing written" "$(lp L3 bogus r7; echo "rc=$?")|$(st 'd["lock_sha"]')" "lock phase bogus unknown — nothing written
rc=2|L2"
echo "== second-pass phases (AINF-637 phase 4): blocked < deployed < suspect < confirmed < failed"
lp L5 deployed r9 'a.service' 'u.service' >/dev/null; D5=$(st 'd["deploy_ts"]')
ok "deployed records deploy_ts = ts" "$(st 'd["deploy_ts"]==d["ts"]')" True
sleep 1
ok "deployed → suspect" "$(lp L5 suspect r10)|$(st 'd["phase"]')" "lock phase suspect for L5|suspect"
ok "suspect keeps the deploy's rev, deploy_ts and pre-switch sets" "$(st '(d["rev"],d["deploy_ts"],d["pre_failed_system"],d["pre_failed_user"])')" "('r9', $D5, ['a.service'], ['u.service'])"
ok "suspect: own ts" "$(st 'd["ts"]>d["deploy_ts"]')" True
ok "deployed again does not undo suspect" "$(lp L5 deployed r11 >/dev/null; st 'd["phase"]')" suspect
ok "suspect → confirmed, deploy facts kept" "$(lp L5 confirmed r12 >/dev/null; st '(d["phase"],d["rev"],d["deploy_ts"])')" "('confirmed', 'r9', $D5)"
ok "confirmed → suspect refused" "$(lp L5 suspect r13)|$(st 'd["phase"]')" "lock phase stays confirmed for L5 (forward-only, not suspect)|confirmed"
ok "the textfile says confirmed" "$(grep -c 'phase="confirmed"' "$W/prom/autodeploy_lock.prom")" 1
ok "confirmed → failed (a later rollback of the same lock)" "$(lp L5 failed r14 >/dev/null; st 'd["phase"]')" failed
ok "deployed → confirmed directly" "$(lp L6 deployed r15 >/dev/null; lp L6 confirmed r16 >/dev/null; st '(d["phase"],d["rev"])')" "('confirmed', 'r15')"
ok "suspect over another lock's record (a deploy overlapped the pass): refused, record kept" "$(lp L7 suspect r17)|$(st '(d["lock_sha"],d["phase"])')" "lock phase suspect for L7 refused: the record is for lock L6|('L6', 'confirmed')"
ok "confirmed over another lock's record: refused" "$(lp L7 confirmed r18 >/dev/null; st 'd["lock_sha"]')" L6
ok "no record at all: refused" "$(python3 "$here/scripts/lock-phase.py" "$W/none.json" "$W/prom" P L8 suspect r20)|$([ -e "$W/none.json" ] && echo yes || echo no)" "lock phase suspect for L8 refused: the record is for lock none|no"
ok "pre_up stored when given, kept by suspect/confirmed" "$(lp L9 deployed r21 '' '' 'vaultwarden stack:plane' >/dev/null; lp L9 confirmed r22 >/dev/null; st '(d["phase"],d["pre_up"])')" "('confirmed', ['vaultwarden', 'stack:plane'])"
ok "no pre_up argument (install.sh): no key" "$(lp L10 deployed r23 >/dev/null; st '"pre_up" in d')" False
rm -rf "$W/prom"
ok "no textfile dir: state file only" "$(lp L4 deployed r8 >/dev/null; st 'd["lock_sha"]')|$([ -e "$W/prom" ] && echo yes || echo no)" "L4|no"

echo "== install: write_lock_phase from install.sh"
fn=$(sed -n '/^write_lock_phase() {/,/^}/p' "$here/install.sh")
[ -n "$fn" ] || { echo "write_lock_phase not found in install.sh"; exit 1; }
eval "$fn"
REAL_PATH=$PATH
setup() {
    rm -rf "${W:?}"/*; mkdir -p "$W/state" "$W/prom" "$W/logs" "$W/store/a" "$W/store/b" "$W/bin"
    touch "$W/autoSystemDeploy.service" "$W/sudo_ok"
    # sudo: -n/-S/-p dropped and the command run, or "a password is required" without $W/sudo_ok; every call logged
    # with -S: the bytes on its stdin go to $W/sudo_stdin (the agent path must send none: pam_unix then reads EOF, never a guess)
    printf '#!/usr/bin/env bash\necho "sudo $*" >>"$W/sudo_calls"\n[ "$1" = -S ] && wc -c >"$W/sudo_stdin"\n[ -e "$W/sudo_ok" ] || { echo "sudo: a password is required" >&2; exit 1; }\nwhile [ "${1#-}" != "$1" ]; do [ "$1" = -p ] && shift; shift; done\nexec "$@"\n' >"$W/bin/sudo"; chmod +x "$W/bin/sudo"
    PATH="$W/bin:$REAL_PATH"; unset SSH_AUTH_SOCK
    git init -q -b main "$W/repo" && ( cd "$W/repo" && mkdir scripts && cp "$here/scripts/lock-phase.py" scripts/ && echo "lock v1" >flake.lock \
        && git -c user.email=t@t -c user.name=t add . && git -c user.email=t@t -c user.name=t commit -qm x )
    ln -s "$W/store/a" "$W/current"; ln -s "$W/store/a" "$W/profile"
    # shellcheck disable=SC2034 # read by the eval'd write_lock_phase
    SCRIPT_DIR=$W/repo DEPLOY_LOG_DIR=$W/logs PROFILE=P SUDO_PASS=""
    export W INSTALL_AUTODEPLOY_UNIT=$W/autoSystemDeploy.service INSTALL_LOCK_STATE_DIR=$W/state INSTALL_LOCK_TEXTFILE_DIR=$W/prom INSTALL_CURRENT_SYSTEM=$W/current INSTALL_SYSTEM_PROFILE=$W/profile
    L=$(git -C "$W/repo" hash-object flake.lock)
}
written() { [ -e "$W/state/lock-status.json" ] && echo yes || echo no; }
setup; echo '{"lock_sha":"old"}' >"$W/logs/last-deploy.json"
write_lock_phase >/dev/null
ok "lock changed, running = profile: deployed" "$(st '(d["lock_sha"],d["phase"],len(d["rev"]))')" "('$L', 'deployed', 40)"
ok "through sudo -n under timeout" "$(cut -d' ' -f1-2 "$W/sudo_calls")" "sudo -n"
setup; echo '{"lock_sha":"old"}' >"$W/logs/last-deploy.json"; rm "$W/sudo_ok"
ok "sudo would prompt: skipped with a line, nothing written" "$(write_lock_phase; written)" "lock phase not written (sudo would prompt, timed out or failed): sudo: a password is required
no"
setup; echo '{"lock_sha":"old"}' >"$W/logs/last-deploy.json"; SUDO_PASS=pw; write_lock_phase >/dev/null; SUDO_PASS=""
ok "password given: sudo -S, written" "$(cut -d' ' -f1-2 "$W/sudo_calls")|$(written)" "sudo -S|yes"
ok "password given: it is what sudo reads" "$(tr -d ' ' <"$W/sudo_stdin")" 3
# 2026-12-14: sudo by agent (pam_ssh_agent_auth) is never consulted by -n; a live agent socket → -S with nothing on stdin
agent_sock() { python3 -c 'import socket,sys;socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$W/agent.sock"; echo 'auth sufficient /nix/store/x/lib/security/pam_ssh_agent_auth.so file=/etc/ssh/sudo_authorized_keys.d/%u' >"$W/pam_sudo"; }
export INSTALL_PAM_SUDO=$W/pam_sudo
setup; echo '{"lock_sha":"old"}' >"$W/logs/last-deploy.json"; agent_sock; SSH_AUTH_SOCK=$W/agent.sock write_lock_phase >/dev/null
ok "agent socket: sudo -S, empty stdin, written" "$(cut -d' ' -f1-2 "$W/sudo_calls")|$(tr -d ' ' <"$W/sudo_stdin")|$(written)" "sudo -S|0|yes"
setup; echo '{"lock_sha":"old"}' >"$W/logs/last-deploy.json"; agent_sock; rm "$W/sudo_ok"
ok "agent socket but the agent does not authenticate: the not-written line, nothing written" "$(SSH_AUTH_SOCK=$W/agent.sock write_lock_phase; written)" "lock phase not written (sudo would prompt, timed out or failed): sudo: a password is required
no"
setup; echo '{"lock_sha":"old"}' >"$W/logs/last-deploy.json"; agent_sock; echo 'auth sufficient pam_unix.so' >"$W/pam_sudo"; SSH_AUTH_SOCK=$W/agent.sock write_lock_phase >/dev/null
ok "agent socket but sudo has no pam_ssh_agent_auth (a desktop's own agent): sudo -n, no PAM attempt" "$(cut -d' ' -f1-2 "$W/sudo_calls")" "sudo -n"
setup; echo '{"lock_sha":"old"}' >"$W/logs/last-deploy.json"; agent_sock; rm "$W/agent.sock"; : >"$W/agent.sock"; SSH_AUTH_SOCK=$W/agent.sock write_lock_phase >/dev/null
ok "SSH_AUTH_SOCK not a socket (stale): sudo -n as before" "$(cut -d' ' -f1-2 "$W/sudo_calls")" "sudo -n"
setup; echo '{"lock_sha":"old"}' >"$W/logs/last-deploy.json"; rm "$W/autoSystemDeploy.service"; write_lock_phase >/dev/null
ok "state dir left over but no autoSystemDeploy unit (flag off): nothing, no sudo" "$(written)|$([ -e "$W/sudo_calls" ] && echo yes || echo no)" "no|no"
setup; printf '{"lock_sha":"%s"}\n' "$L" >"$W/logs/last-deploy.json"; write_lock_phase >/dev/null
ok "lock unchanged: nothing" "$(written)" no
setup; write_lock_phase >/dev/null
ok "no last-deploy.json yet: counts as a change" "$(written)" yes
setup; echo '{"lock_sha":"old"}' >"$W/logs/last-deploy.json"; ln -sfn "$W/store/b" "$W/profile"; write_lock_phase >/dev/null
ok "-b / refused switch (profile ≠ running): nothing" "$(written)" no
setup; printf '{"lock_sha":"%s"}\n' "$L" >"$W/logs/last-deploy.json"; printf '{"lock_sha":"%s","phase":"blocked"}\n' "$L" >"$W/state/lock-status.json"; write_lock_phase >/dev/null
ok "install.sh -b wrote this lock, ring blocked for it: the run without -b lifts it to deployed" "$(st '(d["lock_sha"],d["phase"])')" "('$L', 'deployed')"
setup; printf '{"lock_sha":"%s"}\n' "$L" >"$W/logs/last-deploy.json"; printf '{"lock_sha":"other","phase":"blocked"}\n' >"$W/state/lock-status.json"; write_lock_phase >/dev/null
ok "blocked for another lock, this one unchanged: nothing" "$(st 'd["lock_sha"]')" other
setup; printf '{"lock_sha":"%s"}\n' "$L" >"$W/logs/last-deploy.json"; printf '{"lock_sha":"%s","phase":"blocked"}\n' "$L" >"$W/state/lock-status.json"; ln -sfn "$W/store/b" "$W/profile"; write_lock_phase >/dev/null
ok "blocked, but still before the reboot (profile ≠ running): stays blocked" "$(st 'd["phase"]')" blocked
setup; echo '{"lock_sha":"old"}' >"$W/logs/last-deploy.json"; rm -rf "$W/state"; write_lock_phase >/dev/null
ok "not an autoSystemDeploy node: nothing" "$([ -e "$W/state" ] && echo yes || echo no)" no

echo "passed $pass, failed $fail"
[ "$fail" = 0 ]
