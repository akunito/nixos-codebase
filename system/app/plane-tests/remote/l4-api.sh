#!/usr/bin/env bash
# L4 API functional tests on dev (APLANE-12): L3-00 first, reseed after (always).
source "$(dirname "$0")/common.sh"

creds=$DEV_DIR/qa-credentials.env
manifest=$DEV_DIR/qa-manifest.json
[ -r "$creds" ] && [ -r "$manifest" ] || die "no QA seed (run: run.sh seed)"

log "L3-00 dev safety"
bash "$here/l3_00_dev_safety.sh" >/dev/null || die "dev is not safe — refusing to write to it"

# The files above being readable is NOT the precondition this stage needs, and on 2026-11-10 it was
# true for hours while the users they describe did not exist (someone had deleted dev's QA users by
# hand). L4 then died on its first line with
# `302 …?error_code=5060&error_message=USER_DOES_NOT_EXIST`, which reads like an auth regression and
# is not one. A file is not the state.
#
# Checked against the DATABASE, not with a sign-in. The first version of this probed a real login,
# and that was measured to break the stage it was meant to protect: the auth throttle is 10/min
# (APLANE-28), seed-qa.sh's own contract check spends four logins on C01, and L4-03 spends more — so
# in the self-heal path the extra probe pushed the run over the limit and L4-03 failed with
# RATE_LIMIT_EXCEEDED instead of the USER_DOES_NOT_EXIST it was written to prevent. A row count
# costs nothing, and "the four users exist" is exactly the state that was missing.
#
# No re-check after the reseed either: seed-qa.sh ends in seed_check.sh, whose C01 signs in as all
# four and fails loudly, so a second verdict here would be both redundant and another login.
qa_users_present() {
  local n
  n=$(dev_psql -tAc "select count(*) from users where email in ('qa-alice@plane-tests.invalid','qa-bob@plane-tests.invalid','qa-carol@plane-tests.invalid','qa-guest@plane-tests.invalid')" 2>/dev/null | tr -d '[:space:]')
  [ "$n" = 4 ] || { printf '%s' "${n:-unreadable}"; return 1; }
}
if ! found=$(qa_users_present); then
  log "  the QA seed is not usable (found $found of 4 QA users in dev) — reseeding once"
  seed_log=$(mkenv)
  if ! bash "$here/seed-qa.sh" >"$seed_log" 2>&1; then
    tail -20 "$seed_log" >&2
    die "the QA seed is unusable and reseeding failed (output above)"
  fi
  log "  reseeded; seed_check.sh signed in as all four"
fi

# Reseed after, always — and keep the output when it fails. It used to go to /dev/null in both
# places that call the seed, so a failed reseed surfaced two stages later as something else.
reseed_after() {
  local out
  log "reseeding qa"
  out=$(mktemp)
  bash "$here/seed-qa.sh" >"$out" 2>&1 || { echo "WARN: reseed failed" >&2; tail -20 "$out" >&2; }
  rm -f "$out"
}
trap 'reseed_after; rm -rf "$PT_TMP"' EXIT

rc=0
env PT_BASE=https://plane-dev.local.akunito.com PT_MANIFEST="$manifest" PT_DEV_AIO="$DEV_AIO" \
  PT_QA_PASSWORD="$(envval "$creds" PT_QA_PASSWORD)" \
  PT_QA_TOKEN_ALICE="$(envval "$creds" PT_QA_TOKEN_ALICE)" \
  PT_QA_TOKEN_BOB="$(envval "$creds" PT_QA_TOKEN_BOB)" \
  python3 "$here/l4_api.py" || rc=$?
exit $rc
