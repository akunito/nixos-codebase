#!/usr/bin/env bash
# Unit tests of backup-age-metrics (AINF-631, system/security/restic.nix) with fake stamps in a temp dir:
# present / missing stamps, the missing-since marker (kept across runs, dropped when a stamp appears),
# one block per metric family, 0644 + atomic replace, missing textfile dir, no jobs; then promtool
# `check metrics` on the result. The script is built from the flake (PROFILE, default DESK).
# Not covered: the systemd sandbox of the real unit (root without capabilities, ProtectSystem=strict).
# Usage: scripts/tests/backup-age-metrics-test.sh   (exit 0 = all pass; BODY=path tests another build)
# check NAME 'EXPR' evals EXPR later, so the single quotes and the variables only used there are on purpose:
# shellcheck disable=SC2016,SC2034,SC2329
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
profile=${PROFILE:-DESK}
# git+file, never path: — a path: flake copies the WHOLE checkout into the world-readable store, .git (with
# .git/git-crypt/keys/default) and every untracked file included. git+file copies the tracked files only.
cfg="(builtins.getFlake \"git+file://$here\").nixosConfigurations.$profile"
if [ -z "${BODY:-}" ]; then
  nix build --no-link --impure --expr "$cfg.config.systemd.units.\"backup-age-metrics.service\".unit" || exit 2
  BODY=$(nix eval --raw --impure --expr "$cfg.config.systemd.services.backup-age-metrics.serviceConfig.ExecStart" | cut -d' ' -f1)
fi
promtool=$(nix build --no-link --print-out-paths --impure --expr "$cfg.pkgs.prometheus.cli")/bin/promtool
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/textfile" "$T/state" "$T/bm" "$T/bm-ak"
fail=0
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }
out=$T/textfile/workstation_backup.prom
a="home_backup|aga|$T/bm/home_backup.last-success"
b="home_backup_akunito|akunito|$T/bm-ak/home_backup_akunito.last-success"

touch -d @1764527505 "$T/bm/home_backup.last-success"
"$BODY" "$out" "$T/state" "$a" "$b"; rc=$?
check "exit 0" '[ $rc -eq 0 ]'
check "present stamp -> timestamp" 'grep -qx "workstation_backup_last_success_timestamp_seconds{unit=\"home_backup\",user=\"aga\"} 1764527505" "$out"'
check "missing stamp -> missing_since" 'grep -q "^workstation_backup_stamp_missing_since_timestamp_seconds{unit=\"home_backup_akunito\",user=\"akunito\"} [0-9]\{10\}$" "$out"'
check "missing-since marker created" '[ -f "$T/state/home_backup_akunito.missing-since" ]'
touch -d @1700000000 "$T/state/home_backup_akunito.missing-since"
"$BODY" "$out" "$T/state" "$a" "$b"
check "missing-since persists across runs" 'grep -q "user=\"akunito\"} 1700000000$" "$out"'
touch -d @1764600000 "$T/bm-ak/home_backup_akunito.last-success"
"$BODY" "$out" "$T/state" "$a" "$b"
check "stamp appears -> exported" 'grep -qx "workstation_backup_last_success_timestamp_seconds{unit=\"home_backup_akunito\",user=\"akunito\"} 1764600000" "$out"'
check "marker removed" '[ ! -e "$T/state/home_backup_akunito.missing-since" ]'
check "no missing sample left" '! grep -q "^workstation_backup_stamp_missing_since_timestamp_seconds{" "$out"'
check "families grouped (TYPE lines once each)" '[ "$(grep -c "^# TYPE" "$out")" -eq 2 ]'
check "file mode 0644" '[ "$(stat -c %a "$out")" = 644 ]'
check "no temp files left" '[ "$(ls "$T/textfile" | wc -l)" -eq 1 ]'
check "promtool check metrics" '"$promtool" check metrics < "$out"'
"$BODY" "$T/nodir/x.prom" "$T/state" "$a" >/dev/null; rc=$?
check "missing textfile dir -> exit 0, nothing written" '[ $rc -eq 0 ] && [ ! -e "$T/nodir" ]'
"$BODY" "$T/textfile/empty.prom" "$T/state"
check "no jobs -> headers only" '[ "$(grep -vc "^#" "$T/textfile/empty.prom")" -eq 0 ]'
[ "$fail" -eq 0 ] && echo "ALL PASS" || echo "SOME FAILED"
exit "$fail"
