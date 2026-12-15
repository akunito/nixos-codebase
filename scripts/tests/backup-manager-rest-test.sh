#!/usr/bin/env bash
# Integration tests of the AINF-629 rest target against a real rest-server 0.15 on 127.0.0.1 (temp dir,
# throwaway credentials): scripts/backup-manager.sh --target rest as two fake users, append-only and
# private repos as the server enforces them, and the NAS-side prune + publish scripts of
# system/app/restic-rest-server.nix, built from NAS_PROD with the flag on and dataDir = the temp dir.
# Not covered: the systemd units themselves (socket activation, LoadCredential, PrivateUsers,
# Restart backoff: measured separately, see the comment at requireMount), the tailnet route wait, NFS.
# Usage: scripts/tests/backup-manager-rest-test.sh   (exit 0 = all pass; SLOW=1 adds the 120 s
#        unreachable-server case; PORT=18010 by default)
# check NAME 'EXPR' evals EXPR later, so the single quotes and the variables only used there are on purpose:
# shellcheck disable=SC2016,SC2034,SC2329
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
port=${PORT:-18010}
# git+file, never path: — a path: flake copies the WHOLE checkout into the world-readable store, .git (with
# .git/git-crypt/keys/default) and every untracked file included. git+file copies the tracked files only.
# Profiles and flake-base are imported from that copy too (f.outPath), not from the checkout.
flake="(builtins.getFlake \"git+file://$here\")"
pk() { nix build --no-link --print-out-paths --impure --expr "$flake.nixosConfigurations.NAS_PROD.pkgs.$1" | tail -1; }
RS=$(pk restic-rest-server)/bin/rest-server
RESTIC=$(pk restic)/bin/restic
HT=$(pk apacheHttpd)/bin/htpasswd
promtool=$(pk prometheus.cli)/bin/promtool
SSHFS=$(pk sshfs)/bin
T=$(mktemp -d) || exit 1
cleanup() { [ -n "${srv:-}" ] && kill "$srv" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT
fail=0
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }

# NAS-side scripts, built with the flag on and dataDir = $T/data
cat > "$T/nas.nix" <<EOF
let f = $flake;
  c = (import (f.outPath + "/lib/flake-base.nix") { inputs = f.inputs; self = f;
    profileConfig = let p = import (f.outPath + "/profiles/NAS_PROD-config.nix"); in p // { systemSettings = p.systemSettings // {
      resticRestServerEnable = true; resticRestServerDataDir = "$T/data";
      resticRestServerPruneRepos = [ { login = "t-bob"; repo = "home.restic"; } { login = "t-alice"; repo = "home.restic"; } { login = "t-nobody"; repo = "home.restic"; } ]; }; }; }).nixosConfigurations.system;
in c.config.systemd.units."restic-rest-prune.service".unit
EOF
unit=$(nix build --impure --no-link --print-out-paths -f "$T/nas.nix" | tail -1) || exit 2
prune=$(sed -n 's/^ExecStart=//p' "$unit/restic-rest-prune.service")
publish=$(sed -n 's/^ExecStopPost=+\([^ ]*\) .*/\1/p' "$unit/restic-rest-prune.service")
[ -x "$prune" ] && [ -x "$publish" ] || { echo "could not find the prune/publish scripts in $unit"; exit 2; }

mkdir -p "$T/data" "$T/creds" "$T/state" "$T/cache" "$T/textfile"
for u in bob alice; do
  mkdir -p "$T/homes/$u/myScripts" "$T/homes/$u/docs"
  head -c 24 /dev/urandom | base64 > "$T/homes/$u/myScripts/restic-rest.pass"
  head -c 24 /dev/urandom | base64 > "$T/homes/$u/myScripts/restic-rest.key"
  echo "$u" > "$T/homes/$u/docs/a.txt"
  chmod 600 "$T/homes/$u/myScripts/"*
done
"$HT" -B -c -i "$T/htpasswd" t-bob < "$T/homes/bob/myScripts/restic-rest.pass" 2>/dev/null
"$HT" -B -i "$T/htpasswd" t-alice < "$T/homes/alice/myScripts/restic-rest.pass" 2>/dev/null
"$RS" --listen "127.0.0.1:$port" --path "$T/data" --htpasswd-file "$T/htpasswd" --append-only --private-repos > "$T/server.log" 2>&1 &
srv=$!
sleep 1

# bm USER ARGS…: backup-manager.sh as a fake user (env LOGIN, URL, BACKUP_PASSWORD_FILE pass through)
bm() {
  local u=$1; shift
  env -i PATH="$SSHFS:/run/current-system/sw/bin" HOME="$T/homes/$u" XDG_CACHE_HOME="$T/cache-$u" \
    ${BACKUP_PASSWORD_FILE:+BACKUP_PASSWORD_FILE=$BACKUP_PASSWORD_FILE} BACKUP_RESTIC_BIN="$RESTIC" \
    BACKUP_REST_URL="${URL:-http://127.0.0.1:$port}" BACKUP_REST_USER="${LOGIN:-t-$u}" \
    bash "$here/scripts/backup-manager.sh" "$@" > "$T/last.log" 2>&1
}
renv() { local u=$1; shift; env RESTIC_REST_USERNAME="t-$u" RESTIC_REST_PASSWORD="$(cat "$T/homes/$u/myScripts/restic-rest.pass")" \
  RESTIC_PASSWORD_FILE="$T/homes/$u/myScripts/restic-rest.key" RESTIC_CACHE_DIR="$T/cache-r" "$@"; }
repo() { echo "rest:http://127.0.0.1:$port/t-$1/home.restic"; }

bm bob --auto --target rest --job home; rc=$?
check "--auto never inits a missing repo" '[ $rc -eq 1 ] && grep -q "refusing to init" "$T/last.log" && [ ! -e "$T/data/t-bob" ]'
bm bob --init --target rest; rc=$?
check "--init creates it" '[ $rc -eq 0 ] && [ -f "$T/data/t-bob/home.restic/config" ]'
bm bob --auto --target rest --job home; r1=$?; echo b >> "$T/homes/bob/docs/a.txt"; bm bob --auto --target rest --job home; r2=$?
check "two --auto backups" '[ $r1 -eq 0 ] && [ $r2 -eq 0 ] && [ "$(renv bob "$RESTIC" -r "$(repo bob)" snapshots --json | grep -o "\"short_id\"" | wc -l)" -eq 2 ]'
check "client retention skipped (append-only)" '! grep -q "Applying Policy" "$T/last.log"'
renv bob "$RESTIC" -r "$(repo bob)" forget --keep-last 1 --prune > "$T/forget.log" 2>&1; rc=$?
check "client forget --prune refused (403), snapshots kept" '[ $rc -ne 0 ] && grep -q 403 "$T/forget.log" && [ "$(renv bob "$RESTIC" -r "$(repo bob)" snapshots --json | grep -o "\"short_id\"" | wc -l)" -eq 2 ]'
env RESTIC_REST_USERNAME=t-alice RESTIC_REST_PASSWORD="$(cat "$T/homes/alice/myScripts/restic-rest.pass")" \
  RESTIC_PASSWORD_FILE="$T/homes/bob/myScripts/restic-rest.key" "$RESTIC" --no-cache -r "$(repo bob)" cat config >/dev/null 2>&1; rc=$?
check "private repos: alice cannot read bob's repo" '[ $rc -ne 0 ]'
cp "$T/homes/alice/myScripts/restic-rest.pass" "$T/apass"; echo wrong > "$T/homes/alice/myScripts/restic-rest.pass"
bm alice --init --target rest; rc=$?
check "wrong rest password -> exit 1, nothing created" '[ $rc -eq 1 ] && [ ! -e "$T/data/t-alice" ]'
: > "$T/homes/alice/myScripts/restic-rest.pass"
bm alice --auto --target rest --job home; rc=$?
check "empty rest password file -> explicit error" '[ $rc -eq 1 ] && grep -q "cannot read the rest-server password" "$T/last.log"'
mv "$T/apass" "$T/homes/alice/myScripts/restic-rest.pass"
bm alice --init --target rest && bm alice --auto --target rest --job home; rc=$?
check "alice: own repo init + backup" '[ $rc -eq 0 ]'
cp "$T/homes/alice/myScripts/restic-rest.key" "$T/akey"; echo wrongkey > "$T/homes/alice/myScripts/restic-rest.key"
bm alice --auto --target rest --job home; rc=$?
check "wrong repo key -> exit 1 (restic 12), no init" '[ $rc -eq 1 ] && grep -q "restic exit 12" "$T/last.log"'
mv "$T/akey" "$T/homes/alice/myScripts/restic-rest.key"
LOGIN=t-bob bm alice --auto --target rest --job home; rc=$?
check "login/path mismatch -> exit 1" '[ $rc -eq 1 ]'
mv "$T/homes/bob/myScripts/restic-rest.pass" "$T/bpass"; bm bob --auto --target rest --job home; rc=$?
check "missing rest password file -> dependency error" '[ $rc -eq 1 ] && grep -q "rest-server password file" "$T/last.log"'
mv "$T/bpass" "$T/homes/bob/myScripts/restic-rest.pass"
mv "$T/homes/alice/myScripts/restic-rest.key" "$T/akey2"; cp "$T/akey2" "$T/override.key"
BACKUP_PASSWORD_FILE="$T/override.key" bm alice --auto --target rest --job home; rc=$?
check "BACKUP_PASSWORD_FILE overrides restic-rest.key" '[ $rc -eq 0 ]'
mv "$T/akey2" "$T/homes/alice/myScripts/restic-rest.key"

# NAS side: a separate prune key per repo, added by the client through the append-only server
for u in bob alice; do
  head -c 32 /dev/urandom | base64 > "$T/creds/t-$u--home.restic"
  renv "$u" "$RESTIC" -r "$(repo "$u")" key add --new-password-file "$T/creds/t-$u--home.restic" >/dev/null 2>&1; rc=$?
  check "key add through append-only ($u)" '[ $rc -eq 0 ]'
done
for i in 1 2; do echo "$i" >> "$T/homes/bob/docs/a.txt"; bm bob --auto --target rest --job home; done
env -i INVOCATION_ID=inv1 STATE_DIRECTORY="$T/state" CACHE_DIRECTORY="$T/cache" CREDENTIALS_DIRECTORY="$T/creds" "$prune" > "$T/prune.log" 2>&1; rc=$?
n=$(renv bob "$RESTIC" -r "$(repo bob)" snapshots --json | grep -o '"short_id"' | wc -l)
# 4 same-day snapshots -> 2 kept: the newest (daily) and the oldest (restic keeps the oldest while a
# --keep-weekly/monthly period is not filled yet)
check "NAS prune: forget --prune ok, same-day snapshots dropped" '[ $rc -eq 0 ] && [ "$n" -eq 2 ]'
check "NAS prune: missing repo skipped" 'grep -q "t-nobody/home.restic: no repository yet, skipped" "$T/prune.log"'
check "NAS prune: ok=1 for both repos" '[ "$(grep -c "^restic_rest_prune_last_run_ok{.*} 1$" "$T/state/prune.prom")" -eq 2 ]'
INVOCATION_ID=inv1 SERVICE_RESULT=success "$publish" "$T/state" "$T/textfile"
check "publish on success copies prune.prom" 'cmp -s "$T/state/prune.prom" "$T/textfile/restic_rest_prune.prom"'
check "published file passes promtool check metrics" '"$promtool" check metrics < "$T/textfile/restic_rest_prune.prom"'
bm bob --auto --target rest --job home; rc=$?
check "client backup after the NAS prune" '[ $rc -eq 0 ]'
echo bad > "$T/creds/t-alice--home.restic"
env -i INVOCATION_ID=inv2 STATE_DIRECTORY="$T/state" CACHE_DIRECTORY="$T/cache" CREDENTIALS_DIRECTORY="$T/creds" "$prune" > "$T/prune.log" 2>&1; rc=$?
check "prune failure: exit 1, ok=0 for alice only" '[ $rc -eq 1 ] && grep -qx "restic_rest_prune_last_run_ok{repo=\"t-alice/home.restic\"} 0" "$T/state/prune.prom" && grep -qx "restic_rest_prune_last_run_ok{repo=\"t-bob/home.restic\"} 1" "$T/state/prune.prom"'
INVOCATION_ID=inv2 SERVICE_RESULT=exit-code "$publish" "$T/state" "$T/textfile"
check "publish after a prune that ran: per-repo values kept" 'cmp -s "$T/state/prune.prom" "$T/textfile/restic_rest_prune.prom"'
cp "$T/state/prune.prom" "$T/before.prom"
# a later invocation whose prune never wrote prune.prom (ExecStartPre / credentials failed, timeout)
INVOCATION_ID=inv3 SERVICE_RESULT=exit-code "$publish" "$T/state" "$T/textfile"
bts=$(sed -n 's/^restic_rest_prune_last_success_timestamp_seconds{repo="t-bob\/home.restic"} //p' "$T/before.prom")
check "publish after a run that never pruned: ok=0 for every repo" '[ "$(grep -c "^restic_rest_prune_last_run_ok{.*} 0$" "$T/textfile/restic_rest_prune.prom")" -eq 3 ]'
check "  ... last success carried forward" 'grep -qx "restic_rest_prune_last_success_timestamp_seconds{repo=\"t-bob/home.restic\"} $bts" "$T/textfile/restic_rest_prune.prom"'

if [ -n "${SLOW:-}" ]; then
  URL="http://127.0.0.1:$((port + 1))" bm bob --auto --target rest --job home; rc=$?
  check "unreachable server -> exit 75 after 120 s" '[ $rc -eq 75 ]'
fi
[ "$fail" -eq 0 ] && echo "ALL PASS" || echo "SOME FAILED"
exit "$fail"
