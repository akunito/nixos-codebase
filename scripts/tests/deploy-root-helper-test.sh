#!/usr/bin/env bash
# Tests of dotfiles-deploy-root (system/security/agent-sudo.nix, AINF-717): argument checks, the nix.conf allowlist, the
# rebuild → rollback → delete-generation stamps, notify-deploy's field checks, render-secrets' announcement. Every root
# effect is stubbed (rebuild tool, nix-env, systemd-run, switch-to-configuration, infra-notify, nix eval) and the helper
# runs in a user namespace (uid 0 there, no privilege outside), against a fake system profile in a scratch dir.
#   usage: deploy-root-helper-test.sh [path of a built dotfiles-deploy-root]   (default: the running system's)
# Not covered: real sudo matching, a real switch, the real /etc/secrets.
set -u
H=${1:-$(readlink -f /run/current-system/sw/bin/dotfiles-deploy-root)}
[ -x "$H" ] || { echo "no dotfiles-deploy-root to test (give its path)"; exit 2; }
here=$(cd "$(dirname "$0")/../.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/ddr-test.XXXXXX")
trap 'python3 -I -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$T"' EXIT
mkdir -p "$T/bin" "$T/prof" "$T/st" "$T/secrets"
NR=nixos-rebuild
sed -e "s|^export PATH=/run/wrappers/bin:/run/current-system/sw/bin:|export PATH=$T/bin:/run/current-system/sw/bin:|" \
    -e "s|^SP=/nix/var/nix/profiles/system|SP=$T/prof/system|" \
    -e "s|^ST=/run/dotfiles-deploy-root|ST=$T/st|" \
    -e "s|/etc/nix/nix.conf|$T/nix.conf|" \
    -e "s|readlink -f /run/current-system)|readlink -f $T/current)|" \
    -e "s|/run/current-system/sw/bin/infra-notify|$T/bin/infra-notify|g" \
    -e "s|exec nix-env|exec $T/bin/nix-env|" \
    -e "s#| \(/nix/store/[^ ]*/bin/python3\) -I /nix/store/[^ ]*/render-secret-files.py)#| SECRETS_ROOT=$T/secrets \1 -I $here/scripts/render-secret-files.py)#" \
    "$H" > "$T/h"; chmod +x "$T/h"
grep -q "SECRETS_ROOT=$T/secrets" "$T/h" || { echo "could not stub the renderer path"; exit 2; }
printf 'substituters = https://cache.nixos.org/ https://a.example\nextra-substituters = http://100.64.0.6:5000\n' > "$T/nix.conf"
mksys() { mkdir -p "$T/sys$1/bin"; printf '#!/usr/bin/env bash\necho "STC %s $1" >> %s/log\n[ "$1" = switch ] && ln -sfn %s/sys%s %s/current\nexit $(cat %s/stcrc 2>/dev/null || echo 0)\n' "$1" "$T" "$T" "$1" "$T" "$T" > "$T/sys$1/bin/switch-to-configuration"; chmod +x "$T/sys$1/bin/switch-to-configuration"; }
# fake rebuild: makes generation max+1 unless $T/nonew; activates it for switch; exit code from $T/rc
cat > "$T/bin/$NR" <<EOF
#!/usr/bin/env bash
echo "NR \$* NIXCONF=[\${NIX_CONFIG:-}]" >> $T/log
cd $T/prof
if [ ! -e $T/nonew ]; then
  n=\$(( \$(ls -d system-*-link | sed 's/system-//;s/-link//' | sort -n | tail -1) + 1 ))
  mkdir -p $T/sys\$n/bin; cp $T/sys9/bin/switch-to-configuration $T/sys\$n/bin/; sed -i "s/sys9/sys\$n/; s/STC 9/STC \$n/" $T/sys\$n/bin/switch-to-configuration
  ln -sfn $T/sys\$n system-\$n-link; ln -sfn system-\$n-link system
  [ "\$1" = switch ] && ln -sfn $T/sys\$n $T/current
fi
exit \$(cat $T/rc 2>/dev/null || echo 0)
EOF
cat > "$T/bin/nix-env" <<EOF
#!/usr/bin/env bash
echo "NIXENV \$*" >> $T/log
[ "\$3" = --switch-generation ] && { [ -e $T/prof/system-\$4-link ] || exit 1; ln -sfn system-\$4-link $T/prof/system; }
[ "\$3" = --list-generations ] && ls -d $T/prof/system-*-link
exit 0
EOF
printf '#!/usr/bin/env bash\nu=\nwhile [[ ${1:-} == -* ]]; do [[ $1 == --unit=* ]] && u=${1#--unit=}; shift; done\n"$@"; rc=$?\necho "SDRUN unit=$u rc=$rc $*" >> %s/log\nexit $rc\n' "$T" > "$T/bin/systemd-run"
printf '#!/usr/bin/env bash\necho "NOTIFY $*" >> %s/log\n' "$T" > "$T/bin/infra-notify"
printf '#!/usr/bin/env bash\ncat %s/spec.json\n' "$T" > "$T/bin/nix"
chmod +x "$T/bin/"*
reset_prof() { rm -rf "$T/prof"/* "$T"/sys* "$T/st"/* "$T/nonew" "$T/rc" "$T/stcrc"; mksys 9; mksys 10
  ln -s "$T/sys9" "$T/prof/system-9-link"; ln -s "$T/sys10" "$T/prof/system-10-link"; ln -s system-10-link "$T/prof/system"; ln -sfn "$T/sys10" "$T/current"; }
gen() { local l; l=$(readlink "$T/prof/system"); l=${l#system-}; echo "${l%-link}"; }
running() { readlink "$T/current" | sed 's|.*/sys||'; }
pass=0 fail=0
t() { # name expected-rc args...
  local name=$1 exp=$2; shift 2
  : > "$T/log"
  unshare -r env SUDO_USER=akunito "$T/h" "$@" > "$T/out" 2>&1; local rc=$?
  if [ "$rc" = "$exp" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $name: rc=$rc want $exp :: $(tr '\n' '|' < "$T/out") :: $(tr '\n' '|' < "$T/log")"; fi
}
has() { if grep -qF -- "$2" "$T/$1"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL missing in $1: $2 :: $(tr '\n' '|' < "$T/$1")"; fi; }
hasnt() { if grep -qF -- "$2" "$T/$1"; then fail=$((fail+1)); echo "FAIL unexpected in $1: $2"; else pass=$((pass+1)); fi; }
eq() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2' want '$3'"; fi; }

echo "== nix.conf allowlist"
reset_prof
t subs-ok 0 rebuild switch -- 'substituters = https://cache.nixos.org/ http://100.64.0.6:5000' 'connect-timeout = 30' 'warn-dirty = false' 'builders = @/etc/nix/machines' 'max-jobs = 0' 'cores = 4' 'builders-use-substitutes = true' ''
has log 'NIXCONF=[substituters = https://cache.nixos.org/ http://100.64.0.6:5000'
has log 'warn-dirty = false'
reset_prof
t subs-bad 0 rebuild switch -- 'substituters = https://cache.nixos.org/ https://evil.example' 'substituters = https://cache.nixos.org/?trusted=1' 'substituters = file:///tmp/s' 'post-build-hook = /tmp/x' $'max-jobs = 0\npost-build-hook = /x' 'trusted-public-keys = a:b' 'warn-dirty = true'
has log 'NIXCONF=[]'
has out 'dropped (not on the allowlist): substituters = https://cache.nixos.org/ https://evil.example'
has out 'dropped (not on the allowlist): substituters = https://cache.nixos.org/?trusted=1'
t rebuild-badop 2 rebuild test
t rebuild-nodash 2 rebuild switch x

echo "== rebuild → rollback → delete-generation"
reset_prof
t rebuild 0 rebuild switch
has log 'NOTIFY deploy --status ok --profile DESK --gen-before 10 --gen-after 11'
has log '--via dotfiles-deploy-root'
t delete-before-rollback 3 delete-generation 11
has log 'NOTIFY deploy --status failed'
t rollback 0 rollback
has log 'NIXENV -p'
has log '--switch-generation 10'
has log 'SDRUN unit=dotfiles-deploy-root-rollback-11-'
has log 'STC 10 switch'
has log 'NOTIFY deploy --status rollback'
eq gen-after-rollback "$(gen)" 10
eq running-after-rollback "$(running)" 10
t rollback-twice 3 rollback
has log 'refused rollback'
t delete-other 3 delete-generation 9
t delete-ok 0 delete-generation 11
has log '--delete-generations 11'
t delete-twice 3 delete-generation 11

echo "== failing activation: rollback fails, nothing deletable"
reset_prof
t rebuild-f 0 rebuild switch
echo 1 > "$T/stcrc"
t rollback-stc-fails 1 rollback
has log 'SDRUN unit=dotfiles-deploy-root-rollback-11-'
has log 'rc=1'
has log 'NOTIFY deploy --status rollback'
t delete-after-failed-rollback 3 delete-generation 11

echo "== delete-generation refuses the running system"
reset_prof
t rebuild-r 0 rebuild boot
t rollback-r 0 rollback
ln -sfn "$T/sys11" "$T/current"
t delete-running 3 delete-generation 11
has out 'is the running system'

echo "== no new generation"
reset_prof; touch "$T/nonew"; echo 1 > "$T/rc"
t rebuild-fail 1 rebuild switch
has log 'NOTIFY deploy --status failed'
t rollback-nonew 3 rollback

echo "== N / N+1 / N+2 with a manual rollback between: back to N, not to N+1"
reset_prof                                     # N = 10
t rebuild-n1 0 rebuild switch                  # 11
ln -sfn system-10-link "$T/prof/system"; ln -sfn "$T/sys10" "$T/current"   # manual rollback to 10
t rebuild-n2 0 rebuild switch                  # 12, stamp 10 → 12
eq gen-n2 "$(gen)" 12
t rollback-n2 0 rollback
has log '--switch-generation 10'
eq gen-after "$(gen)" 10
eq running-after "$(running)" 10

echo "== refusals"
reset_prof
t rebuild-moved 0 rebuild switch
mksys 12; ln -s "$T/sys12" "$T/prof/system-12-link"; ln -sfn system-12-link "$T/prof/system"
t rollback-moved 3 rollback
reset_prof
t rebuild-gone 0 rebuild switch
rm "$T/prof/system-10-link"
t rollback-prevgone 3 rollback
reset_prof
t rebuild-notrunning 0 rebuild switch
ln -sfn "$T/sys9" "$T/current"
t rollback-notrunning 3 rollback
reset_prof
t rebuild-boot 0 rebuild boot
eq running-boot "$(running)" 10
t rollback-boot 0 rollback
has log 'STC 10 boot'
eq gen-boot "$(gen)" 10

echo "== notify-deploy"
reset_prof
t nd-ok 0 notify-deploy --status ok --profile DESK --duration 12 --gen-before 1 --gen-after 2 --commit abc123 --by evil --via install.sh --note 'log: x'
has log '--by akunito'
hasnt log 'evil'
t nd-status 2 notify-deploy --status '<b>x</b>'
t nd-gen 2 notify-deploy --status ok --gen-before '1<b>'
t nd-dur 2 notify-deploy --status ok --duration 'a[$(id)]'
t nd-dur-nl 2 notify-deploy --status ok --duration $'5\n'
t nd-commit 2 notify-deploy --status ok --commit ABC
t nd-commit-long 2 notify-deploy --status ok --commit 0123456789012345678901234567890123456789a
t nd-profile 2 notify-deploy --status ok --profile X13
t nd-via 2 notify-deploy --status ok --via autoSystemDeploy
t nd-send 2 notify-deploy --status ok --send hi
t nd-noval 2 notify-deploy --status ok --note

echo "== render-secrets"
echo '{"a.env":{"text":"A\n","mode":"0400","user":"root","group":"root"}}' > "$T/spec.json"
t render-write 0 render-secrets
has log 'NOTIFY deploy --status ok'
has log 'render-secrets: 1 written, 0 unchanged, 0 fixed, 0 refused'
t render-same 0 render-secrets
hasnt log 'NOTIFY'
chmod 644 "$T/secrets/a.env"
t render-fixed 0 render-secrets
has log 'render-secrets: 0 written, 0 unchanged, 1 fixed, 0 refused'
echo '{"a.env":{"text":"A\n","mode":"0400","user":"root","group":"root"},"../x":{"text":"X\n"}}' > "$T/spec.json"
t render-refused 1 render-secrets
has log 'NOTIFY deploy --status failed'
has log '1 refused'
[ ! -e "$T/x" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL ../x written outside"; }

echo "== other verbs"
t prune 0 prune-generations
has log '--delete-generations +8'
t prune-arg 2 prune-generations 3
t check-ok 0 check /home/akunito/.dotfiles DESK
t check-slash 1 check /home/akunito/.dotfiles/ DESK
t stopdrives-bad 2 stop-drives maybe
t bogus 2 bogus
echo "pass=$pass fail=$fail"
[ "$fail" = 0 ]
