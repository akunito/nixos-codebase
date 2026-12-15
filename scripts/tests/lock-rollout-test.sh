#!/usr/bin/env bash
# Tests of scripts/lock-rollout, the forced-rollout cases of scripts/dotfiles-sync and the proven/unproven class of
# user/wm/sway/scripts/waybar-dotfiles-update.sh (AINF-637 phase 6) on a fake machine: a bare origin + DESK's checkout in a
# temp dir; ssh (VPS/NAS), install.sh, curl (farm index), sleep and the confirmation terminal are scripts/files there. The
# farm index is computed on every fetch from origin's main + $W/fs.json (candidate, ring phases, farm mode).
#   happy      candidate → lock in the worktree → install.sh → yes → one lock-only commit on origin/main (parent = main, another
#              session's staged file not in it and still staged) → DESK integrated by dotfiles-sync → NAS → VPS, state removed
#   desk       install.sh red / nix rewrote the lock / last-deploy.json not this run's: stop before any push; resume deploys again
#   no         Diego answers anything but yes: nothing pushed, NAS/VPS untouched; resume asks again and goes on without a 2nd install
#   farm       farm red for the lock, or never builds it: stop after the push, NAS untouched (a timeout never proceeds); resume
#   nas        NAS deploy rc 1 / 75 / phase failed / never reports: stop, VPS untouched; asleep outside the window: 75, NAS not
#              contacted; resume in the window; a record that moved to another lock stops; ssh 255 + phase deployed goes on
#   start      dry-run touches nothing; a dirty or staged lock refuses; lock unchanged (3) = nothing to do; candidate red;
#              main changed flake.nix since the base: stop at the push; main moved elsewhere: the commit is rebuilt on top
#   stops      (phase-6 audit) --resume never deploys a ring whose phase is not pending: failed / revert / record moved →
#              "Do NOT resume", nothing deployed; suspect / blocked → resumes only once the ring heals, without redeploying it;
#              VPS checks NAS again right before its deploy; the state dropped during the DESK deploy → "start again";
#              ssh drop during the candidate → how to check the farm unit; the next start picks that candidate up, never a
#              weekly one or one built for other inputs; a stop after the build (base mismatch) forgets the request
#   abort      before the push: HEAD's lock back in the worktree, state gone
#   sync       dotfiles-sync: a dirty lock identical to main's fast-forwards (level 1 and 2); a failed ff puts the index entry
#              back; a different dirty lock still refuses; the marker is cleaned when main's lock moved elsewhere or after 48 h,
#              and left alone while the rollout waits
#   waybar     ready / unproven (record rolling for that lock, record for another lock, no record) / failed / hidden; phase 7:
#              the farm's "stalled" mark (rolling > 48 h, missing rings, cooldown) and a revert record ("this deploy goes back")
# Not covered: real ssh, sudo, nix-farm-candidate-now / dotfiles-deploy-now (their units), install.sh itself, git push to
# Gitea's protected branch (a bare repo accepts anything), the Nix wrapper.
# Usage: scripts/tests/lock-rollout-test.sh   (exit 0 = all pass; BODY / SYNC_BODY / WAYBAR_BODY test other bodies)
# shellcheck disable=SC2016 # the stubs' bodies expand when they run, not here
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
body=${BODY:-$here/scripts/lock-rollout}
sbody=${SYNC_BODY:-$here/scripts/dotfiles-sync}
wbody=${WAYBAR_BODY:-$here/user/wm/sway/scripts/waybar-dotfiles-update.sh}
W=$(mktemp -d "${TMPDIR:-/tmp}/lock-rollout-test.XXXXXX"); W=$(cd "$W" && pwd -P)
export W
trap 'rm -rf "$W"' EXIT
pass=0; fail=0
ok() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL $1: got '$2' want '$3'"; echo "       last run: $(tail -3 "$W/out" 2>/dev/null | tr '\n' '|' | cut -c1-300)"; fi; }
fake() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$W/bin/$1"; chmod +x "$W/bin/$1"; }
cnt() { local n; n=$(grep -cF -- "$2" "$1" 2>/dev/null); echo "${n:-0}"; }
REAL_PATH=$PATH

setup() {
    rm -rf "${W:?}"/*; mkdir -p "$W/bin"
    git config --file "$W/gitconfig" user.email t@t; git config --file "$W/gitconfig" user.name seed
    export PATH="$W/bin:$REAL_PATH" GIT_CONFIG_GLOBAL="$W/gitconfig"
    git init -q -b main "$W/seed"
    ( cd "$W/seed" && echo "lock v1" >flake.lock && echo "{ }" >flake.nix && echo a >a.txt && git add . && git commit -qm base )
    git clone -q --bare "$W/seed" "$W/origin.git"
    git clone -q "$W/origin.git" "$W/desk"; echo DESK >"$W/desk/.active-profile"; echo .active-profile >>"$W/desk/.git/info/exclude"
    L1=$(git -C "$W/desk" rev-parse HEAD:flake.lock); H0=$(git -C "$W/origin.git" rev-parse main)
    echo "lock v2" >"$W/cand.lock"; C=$(git hash-object "$W/cand.lock")
    printf '{"candidate":{},"rings":{},"farm":"ok","start_lock":"%s","rev_cnt":0}\n' "$L1" >"$W/fs.json"
    # the farm: profiles at main's head/lock (farm "ok" | "red" | "never"), the record for main's lock, the last candidate
    cat >"$W/farm.py" <<'PY'
import json,os,subprocess,sys
W=os.environ["W"]; fs=json.load(open(W+"/fs.json"))
git=lambda *a: subprocess.run(["git","-C",W+"/origin.git"]+list(a),capture_output=True,text=True).stdout.strip()
head=git("rev-parse","main"); lock=git("rev-parse","main:flake.lock")
prof={}
for p in ("NAS_PROD","VPS_PROD","DESK"):
    if fs["farm"]=="never": prof[p]={"status":"ok","rev":"old","lock_sha":fs["start_lock"]}
    else: prof[p]={"status":"failed" if fs["farm"]=="red" and p=="NAS_PROD" else "ok","rev":head,"lock_sha":lock}
if fs.get("record_lock"): rl=fs["record_lock"]
elif fs["farm"]=="never": rl=fs["start_lock"]
else: rl=lock
rec={"lock_sha":rl,"mode":fs.get("mode","human"),"first_seen":1796300000,"state":"done" if rl==fs["start_lock"] else "rolling",
     "rings":{p:{"phase":ph,"ts":1} for p,ph in fs["rings"].items()},"gate_rings":["NAS_PROD","VPS_PROD"]}
c=fs["candidate"]
out={"profiles":prof,"rollout":rec,"candidate_meta":c.get("meta",{}),"candidate":c.get("profiles",{})}
print(json.dumps(out))
PY
    fake curl '[ -e "$W/index_down" ] && exit 22; python3 "$W/farm.py"'
    fake sleep 'echo "$1" >>"$W/slept"'
    # ssh NODE CMD…: the VPS builds candidates and both nodes deploy; rc and the phase each deploy reports come from files
    fake fakessh 'node=$1; shift; echo "$node $*" >>"$W/ssh_calls"
case "$*" in
  true) [ -e "$W/unreach_$node" ] && exit 255; exit 0 ;;
  "sudo nix-farm-candidate-now --lock") cat "$W/cand.lock"; exit 0 ;;
  "sudo nix-farm-candidate-now"*) rc=$(cat "$W/cand_rc" 2>/dev/null || echo 0); [ "$rc" = 3 ] || [ "$rc" = 75 ] && exit "$rc"
    req="$*"; req=${req#sudo nix-farm-candidate-now}; req=${req# }
    python3 - "$(git hash-object "$W/cand.lock")" "$(git -C "$W/origin.git" rev-parse main)" "$rc" "$req" <<PY
import json,os,sys,time
W=os.environ["W"]; f=W+"/fs.json"; fs=json.load(open(f)); n=fs["rev_cnt"]=fs["rev_cnt"]+1; cid="cand-%d" % n
fs["candidate"]={"meta":{"id":cid,"lock_sha":sys.argv[1],"base":sys.argv[2],"started":int(time.time()),"source":"manual","requested":sys.argv[4]},
  "profiles":{p:{"status":"failed" if sys.argv[3]=="1" and p=="VPS_PROD" else "ok","cand":cid,"lock_sha":sys.argv[1]} for p in ("NAS_PROD","VPS_PROD","DESK")}}
json.dump(fs,open(f,"w"))
PY
    exit "$rc" ;;
  "sudo dotfiles-deploy-now") rc=$(cat "$W/deploy_rc_$node" 2>/dev/null || echo 0)
    ph=$(cat "$W/phase_$node" 2>/dev/null || echo deployed)
    [ "$ph" = gone ] && python3 -c "import json,sys;f=sys.argv[1];d=json.load(open(f));d[\"record_lock\"]=\"0123456789abcdef\";json.dump(d,open(f,\"w\"))" "$W/fs.json"
    { [ "$rc" = 0 ] || [ "$rc" = 255 ] || [ -e "$W/phase_$node" ]; } && [ "$ph" != none ] && [ "$ph" != gone ] && python3 -c "import json,sys;f=sys.argv[1];d=json.load(open(f));d[\"rings\"][sys.argv[2]]=sys.argv[3];json.dump(d,open(f,\"w\"))" "$W/fs.json" "$node" "$ph"
    exit "$rc" ;;
esac
exit 99'
    # install.sh DIR PROFILE -s: last-deploy.json with the worktree lock; $W/install_rc, $W/install_rewrite (nix rewrote the lock)
    cat >"$W/install.sh" <<'EOF'
#!/usr/bin/env bash
echo "install $*" >>"$W/install_calls"
[ -x "$W/install_hook" ] && "$W/install_hook" "$1"
[ -e "$W/install_rewrite" ] && echo "lock rewritten" >"$1/flake.lock"
rc=$(cat "$W/install_rc" 2>/dev/null || echo 0); [ "$rc" = 0 ] || exit "$rc"
[ -e "$W/install_nolast" ] && exit 0
printf '{"lock_sha":"%s","ts":%s,"status":"%s"}\n' "$(git -C "$1" hash-object flake.lock)" "$(date +%s)" "$(cat "$W/install_status" 2>/dev/null || echo ok)" >"$W/last-deploy.json"
EOF
    chmod +x "$W/install.sh"
    echo yes >"$W/tty"
    export LOCK_ROLLOUT_DIR="$W/desk" LOCK_ROLLOUT_VPS_SSH="$W/bin/fakessh VPS_PROD" LOCK_ROLLOUT_NAS_SSH="$W/bin/fakessh NAS_PROD" \
        LOCK_ROLLOUT_FARM_URL=https://farm.test/index.json LOCK_ROLLOUT_FARM_IP=127.0.0.1 LOCK_ROLLOUT_INSTALL="$W/install.sh" \
        LOCK_ROLLOUT_SYNC="$sbody" LOCK_ROLLOUT_LAST_DEPLOY="$W/last-deploy.json" LOCK_ROLLOUT_TTY="$W/tty" LOCK_ROLLOUT_CLOCK_HM=1700 \
        LOCK_ROLLOUT_POLL=1 LOCK_ROLLOUT_FARM_WAIT=3 LOCK_ROLLOUT_PHASE_WAIT=3 LOCK_ROLLOUT_CAND_WAIT=3
}
run() { bash "$body" "$@" >"$W/out" 2>&1; echo $?; }
fs() { python3 -c 'import json,sys;f=sys.argv[1];d=json.load(open(f));exec(sys.argv[2]);json.dump(d,open(f,"w"))' "$W/fs.json" "$1"; }
main_lock() { git -C "$W/origin.git" rev-parse main:flake.lock; }
step_of() { sed -n 's/^step=//p' "$W/desk/.git/lock-rollout/state" 2>/dev/null; }
wl() { git -C "$W/desk" hash-object flake.lock; }
deploys() { cnt "$W/ssh_calls" 'sudo dotfiles-deploy-now'; }
deployed_on() { cnt "$W/ssh_calls" "$1 sudo dotfiles-deploy-now"; }
human() { # $1 file $2 content: a commit straight on origin main
    rm -rf "$W/h"; git clone -q "$W/origin.git" "$W/h" && ( cd "$W/h" && echo "$2" >"$1" && git add "$1" && git commit -qm "human: $1" && git push -q origin main ); }

echo "== happy"
setup
echo staged >"$W/desk/other.txt"; git -C "$W/desk" add other.txt
ok "exit 0" "$(run start)" 0
ok "main's lock = candidate" "$(main_lock)" "$C"
ok "one commit on top of the old main" "$(git -C "$W/origin.git" rev-parse main~1)" "$H0"
ok "the commit changes flake.lock only" "$(git -C "$W/origin.git" diff --name-only main~1 main | tr '\n' ' ')" "flake.lock "
ok "commit message names AINF-637 and the candidate" "$(git -C "$W/origin.git" log -1 --format=%s main | grep -c 'AINF-637' )|$(git -C "$W/origin.git" log -1 --format=%s main | grep -c 'cand-1')" "1|1"
ok "another session's staged file not pushed, still staged" "$(git -C "$W/origin.git" ls-tree main --name-only | grep -c other.txt)|$(git -C "$W/desk" diff --cached --name-only)" "0|other.txt"
ok "DESK integrated main (dotfiles-sync), lock clean" "$(git -C "$W/desk" rev-parse HEAD)|$(git -C "$W/desk" status --porcelain -- flake.lock)" "$(git -C "$W/origin.git" rev-parse main)|"
ok "order: candidate, lock, NAS, VPS" "$(cut -d' ' -f1-4 "$W/ssh_calls" | tr '\n' ',')" "VPS_PROD sudo nix-farm-candidate-now,VPS_PROD sudo nix-farm-candidate-now --lock,NAS_PROD true,NAS_PROD sudo dotfiles-deploy-now,VPS_PROD true,VPS_PROD sudo dotfiles-deploy-now,"
ok "install.sh once, DESK -s" "$(cat "$W/install_calls")" "install $W/desk DESK -s"
ok "state removed" "$([ -e "$W/desk/.git/lock-rollout/state" ] && echo yes || echo no)" no
ok "says DONE" "$(cnt "$W/out" 'DONE: lock')" 1
setup
ok "inputs passed to the farm" "$(run start nixpkgs stylix)|$(head -1 "$W/ssh_calls")" "0|VPS_PROD sudo nix-farm-candidate-now nixpkgs stylix"
setup
ok "an input that is not a name is refused" "$(run start 'x;rm')|$([ -e "$W/ssh_calls" ] && echo called || echo none)" "2|none"
setup; echo "warnHM exited 1" >"$W/install_status"
ok "DESK deploy that warned still counts (warning shown)" "$(run start)|$(cnt "$W/out" "DESK's deploy warned: HM exited 1")" "0|1"

echo "== desk"
setup; echo 1 >"$W/install_rc"
ok "install.sh red: exit 1" "$(run start)" 1
ok "nothing pushed" "$(git -C "$W/origin.git" rev-parse main)" "$H0"
ok "no NAS/VPS deploy" "$(deploys)" 0
ok "state: candidate, worktree lock = candidate" "$(step_of)|$(wl)" "candidate|$C"
ok "message: fleet untouched + how to go on" "$(cnt "$W/out" 'Nothing pushed')|$(cnt "$W/out" 'lock-rollout --resume')" "1|1"
rm -f "$W/install_rc"
ok "resume: deploys DESK again and finishes" "$(run --resume)|$(wc -l <"$W/install_calls")|$(main_lock)" "0|2|$C"
setup; touch "$W/install_rewrite"
ok "nix rewrote the lock: stop" "$(run start)|$(cnt "$W/out" 'nix rewrites')|$(git -C "$W/origin.git" rev-parse main)" "1|1|$H0"
setup; touch "$W/install_nolast"
printf '{"lock_sha":"%s","ts":1,"status":"ok"}\n' "$C" >"$W/last-deploy.json"
ok "no last-deploy.json from this run: stop" "$(run start)|$(cnt "$W/out" 'does not show the candidate')|$(deploys)" "1|1|0"

echo "== no"
setup; echo no >"$W/tty"
ok "not confirmed: exit 1" "$(run start)" 1
ok "nothing pushed, NAS/VPS untouched" "$(git -C "$W/origin.git" rev-parse main)|$(deploys)" "$H0|0"
ok "state desk, DESK runs the candidate" "$(step_of)|$(cnt "$W/out" 'DESK runs candidate')" "desk|1"
echo yes >"$W/tty"
ok "resume asks again and goes on, no second install" "$(run --resume)|$(wc -l <"$W/install_calls")|$(main_lock)" "0|1|$C"
setup; rm -f "$W/tty"
ok "no terminal: stop at the confirmation" "$(run start)|$(step_of)|$(git -C "$W/origin.git" rev-parse main)" "1|desk|$H0"

echo "== farm"
setup; fs 'd["farm"]="red"'
ok "farm red: exit 1" "$(run start)" 1
ok "lock pushed, state pushed" "$(main_lock)|$(step_of)" "$C|pushed"
ok "says FAILED for NAS_PROD, NAS untouched" "$(cnt "$W/out" 'FAILED for NAS_PROD')|$(deploys)" "1|0"
ok "message: main carries the lock" "$(cnt "$W/out" 'main carries lock')" 1
fs 'd["farm"]="ok"'
ok "resume: no second push, NAS + VPS" "$(run --resume)|$(git -C "$W/origin.git" rev-list --count "$H0..main")|$(deploys)" "0|1|2"
setup; fs 'd["farm"]="never"'
ok "farm never builds it: timeout stops" "$(run start)|$(cnt "$W/out" 'has not built')|$(deploys)" "1|1|0"

echo "== nas"
setup; echo 1 >"$W/deploy_rc_NAS_PROD"
ok "NAS deploy failed: exit 1, VPS untouched" "$(run start)|$(deployed_on NAS_PROD)|$(deployed_on VPS_PROD)" "1|1|0"
ok "state farm" "$(step_of)" farm
rm -f "$W/deploy_rc_NAS_PROD"
ok "resume: NAS again, then VPS" "$(run --resume)|$(deployed_on NAS_PROD)|$(deployed_on VPS_PROD)" "0|2|1"
setup; echo 75 >"$W/deploy_rc_NAS_PROD"
ok "NAS skipped (75): stop" "$(run start)|$(cnt "$W/out" 'skipped the deploy')|$(deployed_on VPS_PROD)" "1|1|0"
setup; echo failed >"$W/phase_NAS_PROD"
ok "NAS phase failed: stop" "$(run start)|$(cnt "$W/out" "NAS_PROD is 'failed'")|$(deployed_on VPS_PROD)" "1|1|0"
setup; echo none >"$W/phase_NAS_PROD"
ok "NAS never reports (exit 0 alone proves nothing): timeout stops" "$(run start)|$(cnt "$W/out" "has not reported 'deployed'")|$(deployed_on VPS_PROD)" "1|1|0"
setup; export LOCK_ROLLOUT_CLOCK_HM=0900
ok "NAS asleep: 75, NAS not contacted" "$(run start)|$(grep -c '^NAS_PROD' "$W/ssh_calls")|$(step_of)" "75|0|farm"
export LOCK_ROLLOUT_CLOCK_HM=2200
ok "22:00 is outside the window" "$(run --resume)|$(grep -c '^NAS_PROD' "$W/ssh_calls")" "75|0"
export LOCK_ROLLOUT_CLOCK_HM=1600
ok "16:00: resume goes on" "$(run --resume)|$(deployed_on NAS_PROD)|$(deployed_on VPS_PROD)" "0|1|1"
export LOCK_ROLLOUT_CLOCK_HM=1700
setup; echo gone >"$W/phase_NAS_PROD"
ok "the record moved to another lock: stop" "$(run start)|$(cnt "$W/out" 'now describes lock 01234567')" "1|1"
setup; touch "$W/unreach_NAS_PROD"
ok "NAS unreachable: stop before deploying" "$(run start)|$(deployed_on NAS_PROD)" "1|0"
setup; echo 255 >"$W/deploy_rc_VPS_PROD"
ok "VPS ssh dropped (255) but the ring reports deployed: done" "$(run start)|$(cnt "$W/out" 'ended with 255')" "0|1"
setup; fs 'd["rings"]={"NAS_PROD":"n/a"}'; echo none >"$W/phase_NAS_PROD"
ok "NAS already n/a for the lock: no NAS deploy" "$(run start)|$(deployed_on NAS_PROD)|$(deployed_on VPS_PROD)" "0|0|1"

echo "== stops (resume never redeploys a ring that is not pending)"
setup; echo 1 >"$W/deploy_rc_NAS_PROD"; echo failed >"$W/phase_NAS_PROD"
ok "NAS rolled back: stop, VPS untouched" "$(run start)|$(deployed_on NAS_PROD)|$(deployed_on VPS_PROD)" "1|1|0"
rm -f "$W/deploy_rc_NAS_PROD" "$W/phase_NAS_PROD"
ok "resume after a rollback: Do NOT resume, NAS not deployed again" "$(run --resume)|$(cnt "$W/out" 'Do NOT resume')|$(deployed_on NAS_PROD)|$(deployed_on VPS_PROD)" "1|1|1|0"
setup; echo suspect >"$W/phase_NAS_PROD"
ok "NAS suspect: stop" "$(run start)|$(cnt "$W/out" "'suspect'")|$(deployed_on VPS_PROD)" "1|1|0"
rm -f "$W/phase_NAS_PROD"
ok "resume while suspect: stop again, no redeploy" "$(run --resume)|$(deployed_on NAS_PROD)|$(deployed_on VPS_PROD)" "1|1|0"
fs 'd["rings"]["NAS_PROD"]="confirmed"'
ok "healed to confirmed: resume goes on to VPS without redeploying NAS" "$(run --resume)|$(deployed_on NAS_PROD)|$(deployed_on VPS_PROD)" "0|1|1"
setup; echo blocked >"$W/phase_NAS_PROD"; echo 1 >"$W/deploy_rc_NAS_PROD"
ok "NAS blocked: stop, resume never redeploys it" "$(run start)|$(rm -f "$W/deploy_rc_NAS_PROD" "$W/phase_NAS_PROD"; run --resume)|$(cnt "$W/out" 'install.sh -b')|$(deployed_on NAS_PROD)" "1|1|1|1"
setup; export LOCK_ROLLOUT_CLOCK_HM=0900; run start >/dev/null; export LOCK_ROLLOUT_CLOCK_HM=1700; fs 'd["record_lock"]="0123456789abcdef"'
ok "record moved while paused: NAS left alone, Do NOT resume" "$(run --resume)|$(grep -c '^NAS_PROD' "$W/ssh_calls")|$(cnt "$W/out" 'left alone')|$(cnt "$W/out" 'Do NOT resume')" "1|0|1|1"
setup; export LOCK_ROLLOUT_CLOCK_HM=0900; run start >/dev/null; export LOCK_ROLLOUT_CLOCK_HM=1700; fs 'd["mode"]="revert"'
ok "reverted while paused: nothing deployed" "$(run --resume)|$(deploys)|$(cnt "$W/out" 'was reverted')" "1|0|1"
setup; touch "$W/unreach_VPS_PROD"
ok "VPS unreachable after NAS: stop at step nas" "$(run start)|$(step_of)" "1|nas"
rm -f "$W/unreach_VPS_PROD"; fs 'd["rings"]["NAS_PROD"]="failed"'
ok "NAS failed meanwhile: VPS checks NAS again, not deployed" "$(run --resume)|$(deployed_on VPS_PROD)|$(cnt "$W/out" 'Do NOT resume')" "1|0|1"
setup; printf '#!/usr/bin/env bash\nrm -f "$1/.git/lock-rollout/state"\n' >"$W/install_hook"; chmod +x "$W/install_hook"
ok "state dropped during the DESK deploy: start again, state not re-created" "$(run start)|$(cnt "$W/out" 'Go on: lock-rollout start (a new run)')|$(cnt "$W/out" 'resume')|$([ -e "$W/desk/.git/lock-rollout/state" ] && echo state || echo none)" "1|1|0|none"
setup; echo 255 >"$W/cand_rc"
ok "ssh drop during the candidate: says how to check the farm unit" "$(run start)|$(cnt "$W/out" 'systemctl status nix-farm-candidate')|$(cnt "$W/out" 'Go on: lock-rollout start')" "1|1|1"
rm -f "$W/cand_rc"
ok "the next start picks the finished candidate up, no rebuild" "$(run start)|$(grep -c 'nix-farm-candidate-now$' "$W/ssh_calls")|$(cnt "$W/out" 'picking up candidate cand-1')|$(main_lock)" "0|1|1|$C"
setup; echo 255 >"$W/cand_rc"; run start >/dev/null; rm -f "$W/cand_rc"
ok "--rebuild builds again" "$(run start --rebuild)|$(grep -c 'nix-farm-candidate-now$' "$W/ssh_calls")" "0|2"
setup; echo 255 >"$W/cand_rc"; run start >/dev/null; rm -f "$W/cand_rc"
ok "other inputs build again" "$(run start nixpkgs)|$(grep -c 'nix-farm-candidate-now' "$W/ssh_calls" )" "0|3"

setup; mkdir -p "$W/desk/.git/lock-rollout"; echo "-|nixpkgs" >"$W/desk/.git/lock-rollout/request"
fs 'd["candidate"]={"meta":{"id":"weekly-1","lock_sha":"x","base":"y","source":"weekly","requested":""},"profiles":{p:{"status":"ok","cand":"weekly-1"} for p in ("NAS_PROD","VPS_PROD","DESK")}}'
ok "a green weekly candidate is not picked up for start nixpkgs" "$(run start nixpkgs)|$(grep -c 'nix-farm-candidate-now nixpkgs$' "$W/ssh_calls")|$(cnt "$W/out" 'picking up')" "0|1|0"
setup; mkdir -p "$W/desk/.git/lock-rollout"; echo "-|" >"$W/desk/.git/lock-rollout/request"
fs 'd["candidate"]={"meta":{"id":"m-1","lock_sha":"x","base":"y","source":"manual","requested":"nixpkgs"},"profiles":{p:{"status":"ok","cand":"m-1"} for p in ("NAS_PROD","VPS_PROD","DESK")}}'
ok "a manual candidate for other inputs is not picked up" "$(run start)|$(grep -c 'nix-farm-candidate-now$' "$W/ssh_calls")|$(cnt "$W/out" 'picking up')" "0|1|0"
setup; ( cd "$W/desk" && echo '{ x = 1; }' >flake.nix && git commit -qam "local flake.nix" )
ok "base mismatch: stop, request forgotten" "$(run start)|$(cnt "$W/out" 'differ from the candidate')|$([ -e "$W/desk/.git/lock-rollout/request" ] && echo request || echo none)" "1|1|none"
ok "start again builds a new candidate (no loop on the old one)" "$(run start >/dev/null; grep -c 'nix-farm-candidate-now$' "$W/ssh_calls")|$(cnt "$W/out" 'picking up')" "2|0"

echo "== start"
setup
ok "dry-run: exit 0" "$(run start --dry-run)" 0
ok "dry-run: no ssh, no install, no state, tree untouched" "$([ -e "$W/ssh_calls" ] && echo ssh)$([ -e "$W/install_calls" ] && echo install)$([ -e "$W/desk/.git/lock-rollout" ] && echo state)|$(git -C "$W/desk" status --porcelain)|$(git -C "$W/origin.git" rev-parse main)" "||$H0"
setup; echo 1 >"$W/install_rc"; run start >/dev/null; rm -f "$W/install_rc"; sum=$(cat "$W/desk/.git/lock-rollout/state" | sort | md5sum); n=$(wc -l <"$W/ssh_calls")
ok "resume --dry-run: names the next step, touches nothing" "$(run --resume --dry-run)|$(cnt "$W/out" 'next: DESK deploy')|$(sort "$W/desk/.git/lock-rollout/state" | md5sum)|$(wc -l <"$W/ssh_calls")|$(wc -l <"$W/install_calls")" "0|1|$sum|$n|1"
ok "start while a rollout is in progress: refused" "$(run start)|$(wc -l <"$W/ssh_calls")" "1|$n"
setup; echo "lock mine" >"$W/desk/flake.lock"
ok "dirty lock: refused, farm not asked" "$(run start)|$([ -e "$W/ssh_calls" ] && echo called || echo none)" "1|none"
setup; echo "lock mine" >"$W/desk/flake.lock"; git -C "$W/desk" add flake.lock; git -C "$W/desk" show HEAD:flake.lock >"$W/desk/flake.lock"
ok "staged lock: refused" "$(run start)|$([ -e "$W/ssh_calls" ] && echo called || echo none)" "1|none"
setup; echo NAS_PROD >"$W/desk/.active-profile"
ok "not DESK: refused" "$(run start)" 1
setup; echo 3 >"$W/cand_rc"
ok "lock unchanged: nothing to do" "$(run start)|$(cnt "$W/out" 'nothing to roll out')|$([ -e "$W/install_calls" ] && echo install || echo none)|$([ -e "$W/desk/.git/lock-rollout/state" ] && echo state || echo none)" "0|1|none|none"
setup; echo 1 >"$W/cand_rc"
ok "candidate red: stop, nothing written" "$(run start)|$(wl)|$([ -e "$W/desk/.git/lock-rollout/state" ] && echo state || echo none)" "1|$L1|none"
setup; echo 75 >"$W/cand_rc"
ok "farm busy: stop" "$(run start)|$(cnt "$W/out" 'busy')" "1|1"
setup; fake swapssh 'case "$*" in *--lock) echo "lock other" ;; *) exec "$W/bin/fakessh" "$@" ;; esac'
ok "the farm's lock is not the candidate's sha: stop, worktree untouched" "$(LOCK_ROLLOUT_VPS_SSH="$W/bin/swapssh VPS_PROD" run start)|$(cnt "$W/out" "candidate lock is not")|$(wl)" "1|1|$L1"
setup; echo no >"$W/tty"; run start >/dev/null; human flake.nix '{ inputs = 1; }'; echo yes >"$W/tty"
ok "main changed flake.nix since the base: stop at the push" "$(run --resume)|$(cnt "$W/out" 'main changed flake.nix')|$(git -C "$W/origin.git" log -1 --format=%s main)" "1|1|human: flake.nix"
setup; echo no >"$W/tty"; run start >/dev/null; human b.txt b; HB=$(git -C "$W/origin.git" rev-parse main); echo yes >"$W/tty"
ok "main moved elsewhere: commit built on top of it" "$(run --resume)|$(git -C "$W/origin.git" rev-parse main~1)|$(main_lock)|$(git -C "$W/origin.git" show main:b.txt)" "0|$HB|$C|b"
ok "resume with nothing in progress: 0" "$(run --resume)|$(cnt "$W/out" 'no rollout in progress')" "0|1"

echo "== abort"
setup; echo no >"$W/tty"; run start >/dev/null
ok "abort: exit 0, HEAD's lock back, state gone" "$(run abort)|$(wl)|$([ -e "$W/desk/.git/lock-rollout/state" ] && echo state || echo none)" "0|$L1|none"
ok "abort says DESK still runs the candidate" "$(cnt "$W/out" 'still RUNS the candidate')" 1

echo "== sync"
s_setup() { setup; git clone -q "$W/origin.git" "$W/s"; }
sync() { bash "$sbody" -C "$W/s" --quiet >/dev/null 2>&1; echo $?; }
s_setup; human flake.lock "lock v2"; echo "lock v2" >"$W/s/flake.lock"
ok "dirty lock == main's: fast-forward, clean" "$(sync)|$(git -C "$W/s" rev-parse HEAD)|$(git -C "$W/s" status --porcelain)" "0|$(git -C "$W/origin.git" rev-parse main)|"
s_setup; human flake.lock "lock v2"; ( cd "$W/h" && echo z >a.txt && git commit -qam a && git push -q origin main ); echo "lock v2" >"$W/s/flake.lock"; echo mine >"$W/s/a.txt"
ok "ff refused for another path: index entry back to HEAD's" "$(sync)|$(git -C "$W/s" diff --cached --name-only)|$(git -C "$W/s" hash-object flake.lock)" "1||$C"
s_setup; ( cd "$W/s" && echo loc >l.txt && git add l.txt && git commit -qm local ); human flake.lock "lock v2"; echo "lock v2" >"$W/s/flake.lock"
ok "level 2 with the dirty lock == main's: rebuilt, clean" "$(sync)|$(git -C "$W/s" log -1 --format=%s)|$(git -C "$W/s" rev-parse HEAD~1)|$(git -C "$W/s" status --porcelain)" "0|local|$(git -C "$W/origin.git" rev-parse main)|"
s_setup; human flake.lock "lock v2"; echo "lock mine" >"$W/s/flake.lock"
ok "a different dirty lock still refuses" "$(sync)|$(cat "$W/s/flake.lock")" "1|lock mine"
mark() { mkdir -p "$W/s/.git/lock-rollout"; printf 'step=desk\ncandidate_sha=%s\nprev_sha=%s\nstarted=%s\n' "$C" "$L1" "$1" >"$W/s/.git/lock-rollout/state"; }
s_setup; mark "$(date +%s)"; cp "$W/cand.lock" "$W/s/flake.lock"; human flake.lock "lock v9"
ok "marker: main's lock moved elsewhere → HEAD's lock back, marker gone, ff" "$(sync)|$(cat "$W/s/flake.lock")|$([ -e "$W/s/.git/lock-rollout/state" ] && echo marker || echo none)" "0|lock v9|none"
s_setup; mark "$(date +%s)"; cp "$W/cand.lock" "$W/s/flake.lock"; human b.txt b
ok "marker: rollout waiting (main's lock = prev) → lock and marker kept" "$(sync)|$(git -C "$W/s" hash-object flake.lock)|$([ -e "$W/s/.git/lock-rollout/state" ] && echo marker || echo none)|$(git -C "$W/s" rev-parse HEAD)" "0|$C|marker|$(git -C "$W/origin.git" rev-parse main)"
s_setup; mark "$(( $(date +%s) - 49 * 3600 ))"; cp "$W/cand.lock" "$W/s/flake.lock"
ok "marker older than 48 h, main never took it → HEAD's lock back, marker gone" "$(sync)|$(git -C "$W/s" hash-object flake.lock)|$([ -e "$W/s/.git/lock-rollout/state" ] && echo marker || echo none)" "0|$L1|none"
s_setup; mark "$(( $(date +%s) - 49 * 3600 ))"; cp "$W/cand.lock" "$W/s/flake.lock"; human flake.lock "lock v2"
ok "marker: main took the candidate → integrated, marker kept for lock-rollout" "$(sync)|$(git -C "$W/s" status --porcelain)|$([ -e "$W/s/.git/lock-rollout/state" ] && echo marker || echo none)" "0||marker"

echo "== waybar"
w_setup() { # $1 = rollout dict (python), $2 = DESK's farm status/lock
    setup; mkdir -p "$W/home/.dotfiles" "$W/state/dotfiles"; echo DESK >"$W/home/.dotfiles/.active-profile"
    printf '{"rev":"r0","lock_sha":"L0","ts":1}\n' >"$W/state/dotfiles/last-deploy.json"
    python3 -c 'import json,sys;json.dump({"profiles":{"DESK":{"status":sys.argv[2],"rev":"r1","lock_sha":sys.argv[3],"finished":1}},"rollout":eval(sys.argv[1])},open(sys.argv[4],"w"))' "$1" "${2:-ok}" "${3:-L1}" "$W/index.json"
    fake curl 'cat "$W/index.json"'
}
wb() { HOME="$W/home" XDG_STATE_HOME="$W/state" DOTFILES_FARM_URL=https://farm.test/index.json bash "$wbody" status | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["class"]+"|"+d["tooltip"].replace("\n"," / "))'; }
w_setup "{'lock_sha':'L1','state':'rolling','first_seen':1796300000,'rings':{'NAS_PROD':{'phase':'confirmed'},'VPS_PROD':{'phase':'pending'}},'gate_rings':['NAS_PROD','VPS_PROD']}"
ok "record rolling for main's lock: unproven, rings named" "$(wb | cut -d'|' -f1)|$(wb | grep -c 'UNPROVEN, NAS confirmed, VPS pending')" "unproven|1"
w_setup "{'lock_sha':'L1','state':'done','rings':{}}"
ok "record done for that lock: ready" "$(wb | cut -d'|' -f1)|$(wb | grep -c UNPROVEN)" "ready|0"
w_setup "{'lock_sha':'Lx','state':'rolling','rings':{}}" ok L0
ok "lock not moved: ready, whatever the record says" "$(wb | cut -d'|' -f1)" ready
w_setup "{'lock_sha':'Lx','state':'done','rings':{}}"
ok "record for another lock: unproven, no record yet" "$(wb | cut -d'|' -f1)|$(wb | grep -c 'no rollout record')" "unproven|1"
w_setup "None"
ok "no record at all: unproven" "$(wb | cut -d'|' -f1)" unproven
w_setup "{'lock_sha':'L1','state':'rolling','rings':{'NAS_PROD':{'phase':'deployed'}}}" failed
ok "farm build failed: failed" "$(wb | cut -d'|' -f1)" failed
w_setup "{'lock_sha':'L1','state':'rolling','rings':{}}"; printf '{"rev":"r1","lock_sha":"L0","ts":1}\n' >"$W/state/dotfiles/last-deploy.json"
ok "up to date: hidden" "$(wb | cut -d'|' -f1)" hidden
w_setup "{'lock_sha':'L1','state':'rolling','first_seen':1796300000,'rings':{'NAS_PROD':{'phase':'confirmed'},'VPS_PROD':{'phase':'pending'}},'gate_rings':['NAS_PROD','VPS_PROD'],'stalled':{'hours':52,'missing':{'VPS_PROD':'pending'},'cooldown':['VPS_PROD']}}"
ok "rolling > 48 h (farm's stalled mark): unproven, STALLED line names the ring and its cooldown" "$(wb | cut -d'|' -f1)|$(wb | grep -c 'STALLED 52 h: waiting on VPS pending (cooldown)')" "unproven|1"
w_setup "{'lock_sha':'L1','state':'done','mode':'revert','prev_lock_sha':'Lbad0000','reverted':{'lock':'Lbad0000'},'rings':{}}"
ok "main reverted: ready, the tooltip says the click goes back" "$(wb | cut -d'|' -f1)|$(wb | grep -c 'main REVERTED lock Lbad0000 (ring failed): this deploy goes back to L1')" "ready|1"
w_setup "{'lock_sha':'L1','state':'done','mode':'weekly','rings':{}}"
ok "a done weekly record: no revert line" "$(wb | grep -c REVERTED)" 0
fake curl 'exit 7'
ok "index unreachable: hidden" "$(wb | cut -d'|' -f1)" hidden

echo "passed $pass, failed $fail"
[ "$fail" = 0 ]
