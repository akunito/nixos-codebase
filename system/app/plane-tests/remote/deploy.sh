#!/usr/bin/env bash
# plane-deploy (APLANE-14) — the ONLY way to change Plane.
#
#   deploy.sh [--ref REF] [--dev-only] [--config-only] [--rollback prod|dev]
#             [--no-test-check] [--yes]
#
# Deploys OUR OWN images, built from the fork (APLANE-15): frontend, backend, live, space,
# admin and proxy, assembled into one all-in-one image. Nothing is patched at container
# start any more and no code is bind-mounted — what runs is what the commit builds.
#
#   0. rule check — fork code changed without tests → stop (--no-test-check overrides, loudly)
#   1. L1 unit + L2 pytest + L0 build gate, then build the images, from a clean checkout of REF
#   2. image → dev, L3-00 safety, L3 config, L4 API, L5 E2E + VR   any red → stop, dev restored
#   3. image → prod (previous tag kept), L7 read-only smoke        red → rollback, Telegram
#   4. Telegram + the manual checks Diego still owns
#
# A deploy is a compose image swap plus `up -d`, so the container restarts: ~40 s where the
# API answers 502. Rolling back is the same swap in reverse, which is why the previous tag
# is recorded next to the stack.
source "$(dirname "$0")/common.sh"

PROD_HOST=plane.local.akunito.com
DEV_HOST=plane-dev.local.akunito.com
REPO=$GATE_REPO
RELAY=${PLANE_DEPLOY_RELAY:-http://100.64.0.6:8765/deploy}

ref=akunito/mobile-v1.4.1
dev_only=false config_only=false test_check=true assume_yes=false rollback=""
while [ $# -gt 0 ]; do
  case "$1" in
    --ref) ref=${2:?--ref needs a value}; shift 2 ;;
    --dev-only) dev_only=true; shift ;;
    --config-only) config_only=true; shift ;;
    --rollback) rollback=${2:?--rollback needs prod|dev}; shift 2 ;;
    --no-test-check) test_check=false; shift ;;
    --yes|-y) assume_yes=true; shift ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

started=$(date +%s)
summary=""
step() { log "── $*"; summary="$summary
• $*"; }

# Telegram through the infra-bot relay: it identifies the caller by its tailnet IP, so no
# token is needed here (infra-notify itself reads a root-only secret and we run as the user).
notify() {
  local text=$1
  curl -fsS -m 15 -X POST "$RELAY" -H 'Content-Type: application/json' \
    --data "$(python3 -c 'import json,sys; print(json.dumps({"text": sys.argv[1]}))' "$text")" \
    >/dev/null 2>&1 || log "WARN: Telegram relay unreachable — report not sent"
}
fail_out() {
  local what=$1
  notify "❌ <b>plane-deploy failed</b> — $what
<b>ref</b> <code>$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || echo "$ref")</code>$summary"
  die "$what"
}

# ---------------------------------------------------------------- stacks
# AIO_IMAGE and current_image live in common.sh (l7_smoke.sh needs them too).
aio_service() { [ "$1" = "$PROD_DIR" ] && printf 'plane-aio' || printf 'plane-dev-aio'; }

# The API decides when a stack is up, never `/`: the SPA is static files the proxy serves
# the moment the container exists, while gunicorn needs ~40 s more. Checking `/` made the
# suite start against a 502 API.
#
# `/spaces/` is waited for TOO, since APLANE-46. The API probe covers Caddy and gunicorn (:3004) and
# says nothing about :3002, where `reverse_proxy localhost:3002` sends /spaces/
# (apps/proxy/Caddyfile.aio.ce:14-16) — that is `react-router-serve`, started by supervisor at
# priority=15 with no readiness gate of its own. verify_served now fetches all three shells
# immediately after this returns, with `curl -f` and no retry, so a space server that is merely SLOW
# rather than broken would have been read as a broken bundle and routed a HEALTHY prod deploy into a
# rollback. Waiting here is the honest fix: the gate that decides whether prod rolls back should not
# depend on a startup ordering nobody waits for. /god-mode/ needs no probe — Caddy `file_server`
# serves it from disk the moment the container exists.
wait_serving() {
  local host=$1 waited=0 code spaces
  while :; do
    code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "https://$host/api/instances/" || true)
    spaces=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "https://$host/spaces/" || true)
    if [ "$code" = 200 ] && [ "$spaces" = 200 ]; then return 0; fi
    [ "$waited" -ge 300 ] && die "https://$host not serving after ${waited}s (/api/instances/ $code, /spaces/ $spaces)"
    sleep 5; waited=$((waited + 5))
  done
}

# Every asset index.html references must really be served: Caddy's SPA fallback answers a
# missing asset with index.html and 200, so a half-copied bundle looks fine by status alone.
#
# ALL THREE shells since APLANE-46, through the shared shell_assets_check in common.sh. This used to
# be its own copy that only fetched `/` and whose pattern could not see a prefixed asset, which made
# the check guarding the image SWAP strictly weaker than L7-02, running minutes later — the weaker
# check had the better failure handling and the stronger one had the worse. It also had no `-m` on
# the shell fetch, so a server that accepted the connection and never answered would hang the deploy
# with the stack already swapped.
#
# Still a `die`, not a `return`: every call site wraps it in a subshell (`( verify_served … ) || …`)
# precisely so the exit becomes a status the caller can route into a rollback.
#
# /shopping/ since APLANE-62, expected or not from the tag of the image the stack runs NOW — after a
# rollback that is the restored image, which is the right expectation for it (M12).
verify_served() {
  local host=$1 dir=$2 path out bad=0
  for path in / /god-mode/ /spaces/; do
    out=$(shell_assets_check "https://$host" "$path") || bad=1
    log "  $host$path $out"
  done
  out=$(shopping_gate "https://$host" "$(image_tag "$dir")" "$REPO") || bad=1
  log "  $host/shopping/ $out"
  [ "$bad" = 0 ] || die "$host serves a broken bundle"
}

# Point a stack at an image tag and bring it up, and set SWAPPED_FROM to the tag it replaced.
# The tag is recorded to .previous-image FIRST: that file is what --rollback reads, and it is the
# only thing standing between a bad deploy and a rebuild, so it is written BEFORE the swap.
#
# It sets a GLOBAL rather than printing the tag, and it does NOT verify. Both are the APLANE-46 fix
# and both matter. The old `deploy_image` printed the tag and verified at the end, so every caller
# read it as `previous=$(deploy_image …)` — a command substitution. `verify_served` and
# `wait_serving` end in `die`, which is `exit 1`, and inside a substitution that ends only the
# SUBSHELL: the caller got a non-zero status with `previous` EMPTY, took its `|| fail_out` branch
# and died there, so the rollback branch — which lives further down, in the red-smoke arm — was
# never reached. Prod stayed on an image that does not serve its own assets, with a Telegram message
# that said "image → prod" and nothing about why. Verified by reading the code 2026-11-10.
#
# The invariant this restores: once a stack has been swapped, every path out of this script either
# validates it or rolls it back.
SWAPPED_FROM=""   # initialised for set -u; only ever read right after a swap, in the two legs below
# NOTHING in here may `die`. It is called as the condition of an `if !`, so a die ends the whole
# script and the caller never gets to notify anybody — measured 2026-11-10: with no aio tag pinned,
# the first version of this function exited with prod untouched but also with NO Telegram, where the
# old code at least sent one. A `return 1` lets the caller decide, and both legs below have a branch
# for it.
#
# And the substitution did not merely lose the tag, it corrupted it. Measured against the old code
# 2026-11-10: with a broken bundle, `prod_previous` came back as `    /assets/x.js → 200 text/html`
# — verify_served's own diagnostic, because a function's stdout IS the substitution. Had the
# rollback branch ever been reached it would have sed'd the compose file using that line as the
# previous tag. A global cannot be polluted by a diagnostic.
#
# Every mutation is checked, which it was not before, because **errexit is suspended for the whole
# body of a function used as an `if !` condition or on the left of `||`** — measured, and true of
# the old `previous=$(deploy_image …) ||` shape too. So an unchecked `sed -i` here failed SILENTLY:
# compose kept the OLD tag, compose up brought the old image back, wait_serving and verify_served
# both passed because the old bundle is fine, L7 passed, and the deploy reported "✅ prod on <new
# sha>" and recorded that sha while prod ran the old image. A false green, and it poisoned the next
# run's rule check, which diffs from a sha prod never ran. Triggers: a read-only compose file, a tag
# containing `|`, or an aio image pinned on two services (checked 2026-11-10: both stacks pin it
# exactly once today, so that last one is not live).
swap_image() {
  local dir=$1 host=$2 tag=$3
  SWAPPED_FROM=$(current_image "$dir")
  [ -n "$SWAPPED_FROM" ] || { log "  $dir/docker-compose.yml does not pin an $AIO_IMAGE tag"; return 1; }
  # .previous-image first: it is what --rollback reads, so it has to exist before the swap.
  printf '%s %s\n' "$SWAPPED_FROM" "$(date -Iseconds)" >"$dir/.previous-image" || return 1
  sed -i "s|image: ${SWAPPED_FROM}|image: ${AIO_IMAGE}:${tag}|" "$dir/docker-compose.yml" || return 1
  (cd "$dir" && docker compose up -d "$(aio_service "$dir")" >/dev/null) || return 1
  # Subshell on purpose: wait_serving dies after 300s, and from here on a die must not end the
  # script — the caller has to get a status so it can put the stack back.
  ( wait_serving "$host" ) || return 1
}

restore_image() { # dir host previous-tag
  # Both mutations are checked for the reason spelled out above swap_image: every caller invokes
  # this with `||` or inside `( … ) ||`, which suspends errexit in here. An unchecked `sed` meant a
  # failed restore looked successful — wait_serving then answers 200 off the BROKEN image, so the
  # rollback reported "restored to <tag> and that image is broken too" when the old image had never
  # been put back and was fine. That message would send Diego away from `--rollback prod`, the one
  # thing that still worked.
  local dir=$1 host=$2 previous=$3 now
  now=$(current_image "$dir")
  [ -n "$now" ] || { log "  $dir/docker-compose.yml does not pin an $AIO_IMAGE tag"; return 1; }
  sed -i "s|image: ${now}|image: ${previous}|" "$dir/docker-compose.yml" || return 1
  # Checked too, for the reason above: with `|| true` a failed compose up left the NEW container
  # running, wait_serving answered 200 off it, the restore looked successful, and the caller then
  # reported "restored to <tag> and that image is broken too" about an image it never started.
  (cd "$dir" && docker compose up -d "$(aio_service "$dir")" >/dev/null) || return 1
  wait_serving "$host"
}

record_ref() {
  local dir=$1 sha=$2
  printf '%s %s %s\n' "$sha" "$(date -Iseconds)" "$(id -un)" >"$dir/.deployed-ref"
}
deployed_ref() { [ -f "$1/.deployed-ref" ] && cut -d' ' -f1 "$1/.deployed-ref" || true; }

# ---------------------------------------------------------------- rollback
if [ -n "$rollback" ]; then
  case "$rollback" in
    prod) dir=$PROD_DIR host=$PROD_HOST ;;
    dev) dir=$DEV_DIR host=$DEV_HOST ;;
    *) die "--rollback takes prod or dev" ;;
  esac
  previous=$(cut -d' ' -f1 "$dir/.previous-image" 2>/dev/null || true)
  [ -n "$previous" ] || die "no previous image recorded for $rollback"
  log "rolling $rollback back to $previous"
  restore_image "$dir" "$host" "$previous"
  # The ref is cleared and the notify sent BEFORE the verdict, not after. verify_served got stricter
  # in APLANE-46 (three shells instead of one), and with the old order a single false FAIL would
  # `die` before both: the stack IS restored, but `.deployed-ref` would keep naming a sha the stack
  # no longer runs — poisoning the next run's rule check — and NOBODY would be told a rollback had
  # happened. Whatever the bundle verdict, the restore already happened, so the recorded ref is
  # wrong either way and someone has to hear about it.
  rm -f "$dir/.deployed-ref"
  if ( verify_served "$host" "$dir" ); then
    notify "↩️ <b>plane-deploy rollback</b> — $rollback restored to <code>$previous</code>"
    log "rolled back; the deployed ref is now unknown — run plane-deploy again to get back in sync"
    exit 0
  fi
  notify "🚨 <b>plane-deploy rollback</b> — $rollback was restored to <code>$previous</code> and that image does not serve a healthy bundle either"
  die "$rollback was restored to $previous and that image is broken too"
fi

# ---------------------------------------------------------------- 0. the rule
# "No fork change without its tests in the same commit." Checked per commit between what
# prod serves and what is being deployed, so a change can never sneak in behind a docs commit.
# Resolve the ref to ONE commit, here, before any stage runs — and hand that sha to every stage
# instead of the branch name. Each stage's own checkout does `fetch` + `rev-parse origin/<ref>`, so
# passing a branch meant each of them independently took whatever the tip was at the moment it ran.
# A push landing mid-deploy therefore split the run across commits: measured 2026-11-09, the L5 stage
# checked out one commit later than the image it was testing, while the rule check and the recorded
# `.deployed-ref` both named the earlier one. Harmless that time (the later commit touched only a
# lockfile), but the same mechanism can build an image from code that L1/L2 never saw.
# Unconditional, not inside the rule-check block: `to` has to exist under --no-test-check too.
git -C "$REPO" fetch -q origin "+refs/heads/*:refs/remotes/origin/*" 2>/dev/null || true
to=$(git -C "$REPO" rev-parse --verify -q "origin/$ref^{commit}" || git -C "$REPO" rev-parse --verify "$ref^{commit}") \
  || die "cannot resolve $ref to a commit"

if $test_check && ! $config_only; then
  step "0. rule check (tests ship with the code)"
  from=$(deployed_ref "$PROD_DIR")
  if [ -z "$from" ]; then
    log "  prod has no recorded ref yet — nothing to compare, skipping (it is recorded from now on)"
  else
    offenders=""
    for c in $(git -C "$REPO" rev-list --no-merges "$from..$to"); do
      files=$(git -C "$REPO" show --name-only --format= "$c")
      # the backend is ours too since APLANE-15, so apps/api/plane counts as fork code and
      # apps/api/plane/tests as its tests (a tests-only commit matches both and is fine)
      # apps/web/vite.shopping*.ts and apps/web/package.json since APLANE-62: the app's and the worker's builds
      # (vite.shopping.config.ts, vite.shopping-sw.config.ts, vite.shopping.worker.ts: the precache list and
      # version; the last two missed until the APLANE-67 review) and the dependency list that decides what the
      # image contains (plan, "Gate changes").
      grep -qE '^(apps/web/(core|app|ce|helpers|lib|styles)/|apps/web/vite\.shopping[^/]*\.ts$|apps/web/package\.json$|apps/api/plane/|packages/)' <<<"$files" || continue
      # Test locations, and why the list grew on 2026-11-09: this rule knew only apps/web/tests and
      # apps/api/plane/tests, so the commits that gave apps/live, packages/codemods and
      # packages/editor their FIRST tests would each have been flagged as "fork code, no tests" —
      # the rule would have rejected the very commits that fixed the gap it exists to prevent.
      # All three put their suites in <package>/tests/, hence the generic packages/*/tests/ arm.
      if grep -qE '^(apps/web/tests/|apps/api/plane/tests/|apps/live/tests/|packages/[^/]+/tests/)' <<<"$files"; then continue; fi
      offenders="$offenders  $(git -C "$REPO" log --format='%h %s' -1 "$c")
"
    done
    [ -z "$offenders" ] || {
      printf 'These commits change fork code without touching any tests/ directory:\n%s' "$offenders"
      fail_out "the tests-with-every-change rule (use --no-test-check only deliberately)"
    }
    log "  every code commit in $from..$to brings tests"
  fi
fi
$test_check || { log "WARN: --no-test-check — the tests-with-every-change rule is being skipped"; summary="$summary
• ⚠️ rule check SKIPPED (--no-test-check)"; }

# ---------------------------------------------------------------- 1. build + unit
if ! $config_only; then
  # Cheap and isolated first (L1 ~1 min, L2 ~20 s), then the build gate, then the images:
  # nothing is worth a 20-minute image build if a unit test already says no.
  # Every stage gets the pinned sha, never "$ref" — see the note above the resolution.
  step "1. L1 unit + L2 pytest + L0 build gate @ $ref ($(git -C "$REPO" rev-parse --short "$to"))"
  bash "$here/fork-suite.sh" unit "$to" || fail_out "L1 unit tests"
  bash "$here/l2_pytest.sh" "$to" || fail_out "L2 backend tests"
  bash "$here/fork-suite.sh" build "$to" || fail_out "L0 build gate"
  step "1b. building our images"
  sha=$(bash "$here/build_images.sh" "$to" | tail -1) || fail_out "building the images"
  [ -n "$sha" ] || fail_out "the image build printed no tag"
fi

# ---------------------------------------------------------------- 2. dev + the full suite
step "2. dev"
dev_previous=""
# Subshell + `|| log`, mirroring prod_rollback: a bare call let restore_image's wait_serving die
# after 300s and the `fail_out` that follows every use of this never ran — measured 2026-11-10, dev
# was correctly restored and NOBODY was told. `return 0` so the caller's own fail_out decides.
restore_dev() {
  [ -n "${dev_previous:-}" ] && { ( restore_image "$DEV_DIR" "$DEV_HOST" "$dev_previous" ) || log "  the dev restore itself failed"; }
  return 0
}
if ! $config_only; then
  # A guard whose own logic is broken passes everything: its self-test first (plan: every new check
  # has one). About a second, no network.
  bash "$here/shopping_selftest.sh" >/dev/null || fail_out "the /shopping/ check's self-test"
  log "  image → dev"
  # SWAPPED_FROM is set before the compose file is touched, so it is valid even when the swap
  # fails halfway — which is the whole point of not reading it out of a command substitution.
  if ! swap_image "$DEV_DIR" "$DEV_HOST" "$sha"; then
    dev_previous=$SWAPPED_FROM; restore_dev; fail_out "image → dev (dev restored)"
  fi
  dev_previous=$SWAPPED_FROM
  ( verify_served "$DEV_HOST" "$DEV_DIR" ) || { restore_dev; fail_out "dev serves a broken bundle (dev restored)"; }
fi

bash "$here/l3_00_dev_safety.sh" || { restore_dev; fail_out "L3-00 dev safety"; }
bash "$here/l3_config.sh" dev || { restore_dev; fail_out "L3 config contract (dev)"; }
if ! $config_only; then
  bash "$here/l4-api.sh" || { restore_dev; fail_out "L4 API"; }
  e2e_log=$PT_TMP/e2e.log
  # Shopping baselines that did not exist yet are created by their own tests (shopping.spec.ts), and
  # nobody has looked at a created baseline. Counted from the files on disk, not from the log (no
  # dependence on what the reporter prints), and BEFORE the verdict: a baseline created in a red run
  # is compared against silently from the next run on (phase 4 re-review).
  touch "$PT_TMP/e2e-start"
  e2e_ok=true
  bash "$here/fork-suite.sh" e2e "$to" 2>&1 | tee "$e2e_log" || e2e_ok=false
  created=$(find "$REPO/apps/web/tests/e2e" -name '*.png' -newer "$PT_TMP/e2e-start" 2>/dev/null | wc -l)
  [ "$created" = 0 ] || summary="$summary
• 🖼 $created new visual baseline(s) created — look at them on the runner before trusting them"
  $e2e_ok || { restore_dev; fail_out "L5 E2E + visual regression"; }
  # A test that only passed on its retry still means something is unstable — say so out loud
  # instead of letting a green summary swallow it.
  flaky=$(grep -cE '^\s+[0-9]+ flaky' "$e2e_log" || true)
  if [ "$flaky" != 0 ]; then
    grep -B1 -A3 'flaky' "$e2e_log" | head -20
    summary="$summary
• ⚠️ E2E had flaky tests (passed on retry) — see the runner log"
  fi
  record_ref "$DEV_DIR" "$sha"
fi
log "  dev is green"

if $dev_only; then
  notify "✅ <b>plane-deploy — dev only</b>
<b>ref</b> <code>${sha:-config}</code>$summary
prod untouched."
  log "dev-only run finished in $(( ($(date +%s) - started) / 60 )) min"
  exit 0
fi

# ---------------------------------------------------------------- 3. prod
# Without a tty (systemd-run, cron, a hook) there is nobody to answer, so --yes becomes
# mandatory: never let an unattended run walk into prod on its own.
if ! $assume_yes; then
  [ -t 0 ] || die "prod needs --yes when there is no terminal to ask at"
  read -rp "Deploy ${sha:-config} to PROD? [y/N] " answer
  [ "$answer" = y ] || die "stopped before prod"
fi

step "3. prod"
prod_previous=""
# Every CHECKED failure after the prod swap goes through here, so there is one rollback path instead
# of one that worked (the red smoke) and one that did not exist (a broken bundle, APLANE-46). The
# restored image is verified too: if THAT is broken there is nothing left to try, so a die is right.
# Not routed through here, and worth knowing: a signal (see the trap below) and anything that fails
# after L7 has already gone green.
prod_rollback() { # why
  local why=$1
  trap - INT TERM HUP   # a second signal must not re-enter this
  # A --config-only run never swaps, so there is nothing to put back: say that instead of
  # announcing a rollback that did not happen (the old code sent "restored to none").
  if [ -z "$prod_previous" ]; then
    notify "❌ <b>plane-deploy failed on prod</b> — $why
<b>ref</b> <code>${sha:-config}</code>; nothing had been swapped, so prod is untouched$summary"
    die "$why (prod untouched — no image had been swapped)"
  fi
  log "$why — rolling prod back"
  # Subshell + `|| log`, not a bare call: restore_image ends in wait_serving, which dies after 300s,
  # and a die here would end the script BEFORE the Telegram below. Failing silently is the one thing
  # a rollback must never do, so the notify has to be reachable from every path through this.
  ( restore_image "$PROD_DIR" "$PROD_HOST" "$prod_previous" ) || log "  the restore itself reported a failure"
  ( verify_served "$PROD_HOST" "$PROD_DIR" ) || {
    notify "🚨 <b>plane-deploy ROLLED BACK AND PROD IS STILL BROKEN</b> — $why
<b>ref</b> <code>${sha:-config}</code>, restored to <code>${prod_previous:-none}</code> and that image does not serve its assets either$summary"
    die "prod was rolled back to ${prod_previous:-none} and that image is broken too"
  }
  notify "🚨 <b>plane-deploy ROLLED BACK</b> — $why
<b>ref</b> <code>${sha:-config}</code>, prod restored to <code>${prod_previous:-none}</code>$summary"
  die "prod rolled back: $why"
}
if ! $config_only; then
  # The trap goes up BEFORE the swap, not after it. The first version of this put it after
  # swap_image returned, with a comment claiming it covered "a 40-300s wait" — and that wait is
  # wait_serving INSIDE swap_image, so the one window the trap was written for was the only one it
  # did not cover. A SIGTERM there (a systemd-run timeout, a dropped ssh, or Ctrl-C on a deploy that
  # "looks stuck") hit an untrapped shell: prod on the new image, .previous-image written, nothing
  # validated, no Telegram.
  #
  # `${prod_previous:-$SWAPPED_FROM}` is what makes it safe this early: SWAPPED_FROM is "" until
  # swap_image's first statement, and prod_rollback answers an empty prod_previous with its
  # "nothing had been swapped, so prod is untouched" branch. So a signal before the swap reports
  # the truth, and one during the wait rolls back.
  # HUP as well as INT/TERM, as insurance — NOT because a dropped ssh is known to send it. The
  # opposite is measured: on 2026-11-04 a `ssh … plane-deploy --dev-only` whose connection died
  # mid-run carried on and finished dev green, and ssh's own 255 says nothing about the remote
  # command. So on this path SIGHUP is evidently not delivered, or not fatal. It costs nothing to
  # catch, and if it ever does arrive the window it would land in is the one this trap exists for:
  # prod swapped, .previous-image written, nothing validated, no Telegram.
  trap 'prod_previous=${prod_previous:-$SWAPPED_FROM}; prod_rollback "interrupted by a signal"' INT TERM HUP
  if ! swap_image "$PROD_DIR" "$PROD_HOST" "$sha"; then
    prod_previous=$SWAPPED_FROM; prod_rollback "prod did not come up on the new image"
  fi
  prod_previous=$SWAPPED_FROM
  log "  previous image kept: $prod_previous"
  # Both arguments: with only the host, `set -u` killed the check after the swap ($2 unbound) and every
  # prod deploy since APLANE-62 rolled itself back as a "broken bundle" (measured 2026-11-21).
  ( verify_served "$PROD_HOST" "$PROD_DIR" ) || prod_rollback "prod serves a broken bundle"
fi

if bash "$here/l7_smoke.sh" prod; then
  log "  L7 smoke green"
  trap - INT TERM HUP   # prod is validated: an interrupt from here must NOT undo a good deploy
else
  prod_rollback "L7 smoke failed on prod"
fi
# Not fail_out/rollback: by here prod is swapped, verified and L7-green, so a failure to write a
# bookkeeping file must not exit before the report below. Measured: an unwritable .deployed-ref used
# to kill the script under set -e with no Telegram at all, success or failure.
$config_only || record_ref "$PROD_DIR" "$sha" || { log "  WARN: could not record the deployed ref"; summary="$summary
• ⚠️ could not write .deployed-ref on prod — the next run's rule check will diff from the wrong sha"; }

# ---------------------------------------------------------------- 4. report
minutes=$(( ($(date +%s) - started) / 60 ))
manual=""
$config_only || manual="
<b>Manual checks (frontend changed):</b> iPhone PWA, Android, passkey sign-in."
notify "✅ <b>plane-deploy green</b> — prod on <code>${sha:-config}</code> in ${minutes} min$summary$manual"
log "deployed ${sha:-config} to prod in ${minutes} min"
$config_only || cat <<EOF

Manual checks left to you (the suite cannot do these):
  - iPhone: open the PWA, check the sidebar drawer and a pinned ticket
  - Android: same, plus the Display sheet
  - sign in once with a passkey through Pocket ID
EOF
