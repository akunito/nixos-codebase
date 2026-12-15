# Shared helpers for the Plane test scripts. Sourced, runs on VPS_PROD.
# Secrets are read from the stacks' .env files into variables and handed to
# containers through --env-file (mode 600, removed on exit) — never on a
# command line, never printed.

set -euo pipefail

DEV_DIR=$HOME/.homelab/plane-dev
PROD_DIR=$HOME/.homelab/plane
DEV_AIO=plane-dev-aio
DEV_DB=plane-dev-db
DEV_REDIS=plane-dev-redis
DEV_MQ=plane-dev-mq
DEV_MAILPIT=plane-dev-mailpit
# Workspaces that are not copied to dev (APLANE-19).
DEV_DROP_WORKSPACES="friend leftyspace"

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die() { printf '[%s] FATAL: %s\n' "$(date +%H:%M:%S)" "$*" >&2; exit 1; }

# envval FILE KEY -> value (surrounding quotes stripped)
envval() {
  local v
  v=$(grep -m1 "^$2=" "$1" | cut -d= -f2-) || die "$2 missing in $1"
  v=${v%\"}; v=${v#\"}; v=${v%\'}; v=${v#\'}
  printf '%s' "$v"
}

# One private temp dir per run; everything in it is removed on exit. (A list of
# files would not work: mkenv is called inside $(...), a subshell.)
PT_TMP=$(mktemp -d)
chmod 700 "$PT_TMP"
trap 'rm -rf "$PT_TMP"' EXIT

# mkenv -> path of a new 600 file inside PT_TMP
mkenv() {
  local f
  f=$(mktemp -p "$PT_TMP")
  chmod 600 "$f"
  printf '%s' "$f"
}

running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; }

wait_healthy() {
  local name=$1 timeout=${2:-300} waited=0 state
  while :; do
    state=$(docker inspect -f '{{.State.Health.Status}}' "$name" 2>/dev/null || echo missing)
    [ "$state" = healthy ] && return 0
    [ "$waited" -ge "$timeout" ] && die "$name not healthy after ${timeout}s (state: $state)"
    sleep 5; waited=$((waited + 5))
  done
}

# dev_psql [psql args...] — runs inside plane-dev-db against the DEV database only.
dev_psql() {
  docker exec -i "$DEV_DB" psql -v ON_ERROR_STOP=1 -q \
    -U "$(envval "$DEV_DIR/.env" POSTGRES_USER)" -d "$(envval "$DEV_DIR/.env" POSTGRES_DB)" "$@"
}

# prod_env_file -> env-file with read credentials for the prod database
# (shared NixOS Postgres, reached from the dev-db container at 10.0.2.2).
prod_env_file() {
  local f
  f=$(mkenv)
  {
    echo "PGHOST=10.0.2.2"
    echo "PGPORT=$(envval "$PROD_DIR/.env" DATABASE_PORT 2>/dev/null || echo 5432)"
    echo "PGUSER=$(envval "$PROD_DIR/.env" POSTGRES_USER)"
    echo "PGPASSWORD=$(envval "$PROD_DIR/.env" POSTGRES_PASSWORD)"
    echo "PGDATABASE=$(envval "$PROD_DIR/.env" POSTGRES_DB)"
  } >"$f"
  printf '%s' "$f"
}

# prod_psql_ro SQL — read-only query against prod (default_transaction_read_only).
prod_psql_ro() {
  local f
  f=$(prod_env_file)
  docker exec -i --env-file "$f" -e PGOPTIONS='-c default_transaction_read_only=on' \
    "$DEV_DB" psql -v ON_ERROR_STOP=1 -qAt -c "$1"
}

# shell_assets_check BASE PATH — fetch one SPA shell and probe every JS/CSS asset it references.
# Prints ONE line (the report, for the caller to put in its own PASS/FAIL or log line) and returns
# 0 when the bundle is intact, 1 when it is not. It never dies: a caller that is mid-deploy decides
# what a broken bundle means, and its only stdout is the report, so `out=$(shell_assets_check …)`
# is safe — this file has been bitten before by a function whose diagnostics became its value.
#
# Shared by l7_smoke.sh (L7-02/02b/02c) and deploy.sh (verify_served) since APLANE-46. They had two
# copies and they drifted: deploy.sh's was strictly weaker, which meant the check guarding the image
# SWAP was worse than the one running minutes later — and on dev it is the ONLY asset check there is.
#
# A MISSING asset answers 200 text/html on ALL THREE paths, so the status alone proves nothing and
# the content type is the whole guard. Measured 2026-11-10 against dev: a bogus /god-mode/assets/x.js,
# /spaces/assets/x.js and /assets/x.js each came back 200 text/html, and a real one 200
# application/javascript. Two different mechanisms produce that, which is why the check is per-URL
# rather than per-server: web and /god-mode are Caddy `file_server` with
# `try_files {path} {path}/ /index.html` (Caddyfile.aio.ce:29-33 and 43-47; since APLANE-83
# /shopping/assets/* is its own block, :36, a plain file_server that 404s), while /spaces is
# `reverse_proxy localhost:3002` (:14-16) and the fallback is react-router-serve's own.
#
# Both `|| true`s are INSURANCE, not currently load-bearing, and the difference is worth stating
# because the previous version of this comment got it wrong. grep exits 1 when it matches nothing
# and `grep -c` exits 1 on a count of 0, so under `set -euo pipefail` a shell with no asset
# references at all — exactly the broken deploy this exists for — would die at the first assignment
# instead of reporting a failure. That is what happened when `shell_assets` was called BARE
# (reproduced 2026-11-10: the line after it never ran). Both call sites today wrap this function in
# `$( )` inside an `if`, and errexit is suspended for the WHOLE BODY of a function invoked that way:
# measured 2026-11-11, stripping both guards left the output byte-identical across healthy,
# half-copied, zero-asset and refused fixtures. Stripping them AND calling it bare exits 1 and never
# reaches the next line. So they cost nothing and they are what makes a future bare caller safe.
#
# The `grep -v` is the other half of the prefix fix. The pattern is greedy and unanchored, so on an
# ABSOLUTE url it starts matching before the path: measured 2026-11-10,
# `https://cdn.example.com/assets/vendor-abc.js` yields `//cdn.example.com/assets/vendor-abc.js` and
# `../../assets/up-y.js` yields `/../assets/up-y.js`. Probed against the base those are local paths
# that try_files answers with index.html and 200, i.e. a FALSE FAIL on a healthy deploy. Dropping
# them is also the right semantics: this asks "is OUR bundle intact", and an off-origin asset is not
# ours to serve.
#
# `-m 15` on both curls is load-bearing too: 17 of these requests go through
# `reverse_proxy localhost:3002` to react-router-serve, the one upstream here that can accept a
# connection and never answer, and a hang would hang plane-deploy with prod already on the
# unvalidated image. The `|| true` on `read`: a curl that writes NOTHING (it rejects the URL before
# connecting) leaves `read` at EOF, which returns 1 — measured, `read -r a b < <(printf '')` aborts
# the script. A curl that fails while still writing (DNS, refused) emits `000 ` and lands in the
# `*)` branch, which is a correct failure.
# The asset regex must keep the PATH PREFIX, and that prefix is an image constant rather than a
# deployment detail: Dockerfile.admin bakes VITE_ADMIN_BASE_PATH=/god-mode and Dockerfile.space
# VITE_SPACE_BASE_PATH=/spaces, which vite.config.ts consumes as `base`. So admin's shell references
# `/god-mode/assets/*.js` and space's `/spaces/assets/*.js` identically on dev and prod. The older
# `/assets/…` pattern matched the TAIL of those urls: measured 2026-11-10 against prod, it returned
# `/assets/classname-CGwMw9t9-Cey8bk9B.js` for god-mode and that url answers 200 text/html, i.e. it
# would have failed a perfectly healthy deploy. The asymmetry worth knowing: Caddy serves admin with
# `handle_path /god-mode*`, which STRIPS the prefix, so on disk the files are /app/admin/assets/*
# with no prefix at all, while /spaces uses prefix-preserving `handle`.
#
# On `/` both patterns selected the same set when measured (39 on prod, 35 on a local build) — that
# is a measurement of today's shell, not an invariant: the new pattern can only ever select a
# superset, except where two `assets/…` references merge into one match.
shell_assets_check() {
  local base=$1 path=$2 shell assets n missing="" a code type
  shell=$(curl -fsS -m 15 "$base$path") || { printf 'the shell itself did not load'; return 1; }
  assets=$(grep -oE '/[A-Za-z0-9._/-]*assets/[A-Za-z0-9._-]+\.(js|css)' <<<"$shell" \
             | grep -vE '^//|/\.\./' | sort -u || true)
  n=$(grep -c . <<<"$assets" || true)
  for a in $assets; do
    read -r code type < <(curl -sS -m 15 -o /dev/null -w '%{http_code} %{content_type}\n' "$base$a") || true
    case "$a:$type" in
      *.js:*javascript*|*.css:text/css*) [ "$code" = 200 ] || missing+=" $a=$code" ;;
      *) missing+=" $a=$code/${type%%;*}" ;;
    esac
  done
  # The floor stays at 3 on purpose — the assertion is "the bundle is there and loads", and an exact
  # count changes on every build. Counts on dev 2026-11-10: web 39, admin 15, space 17.
  if grep -q '<title>Plane' <<<"$shell" && [ "$n" -ge 3 ] && [ -z "$missing" ]; then
    printf '%s assets load' "$n"; return 0
  fi
  printf 'assets=%s missing:%s' "$n" "${missing:- none}"; return 1
}

# The runner's checkout, and the AIO image a stack pins. Here rather than in deploy.sh since APLANE-62:
# l7_smoke.sh needs the running image's tag to know whether to expect /shopping/.
GATE_REPO=$HOME/.cache/plane-tests/plane-up
AIO_IMAGE=plane-aku/aio-community
current_image() { grep -oE "^\s+image: ${AIO_IMAGE}:[A-Za-z0-9._-]+" "$1/docker-compose.yml" | awk '{print $2}'; }
image_tag() { local i; i=$(current_image "$1"); [ -n "$i" ] && printf '%s' "${i##*:}"; }

# ---------------------------------------------------------------- /shopping/ (APLANE-62)
# The standalone shopping app, built into the web image at /shopping/ by apps/web's second Vite build.
#
# EXPECTATION comes from the image, never from the server (plan, "Gate changes"; brief, gate point 1):
# a check that ran "if the app answers" would pass exactly when a broken build left the app out. The
# running image's tag is the commit it was built from, and that commit's tree has the package or not.
# M12 (measured 2026-11-19 on the runner): `git cat-file -e <tag>:packages/shopping-app/package.json`
# answers right for both running images and for the one .previous-image names. A tag whose commit the
# checkout lacks gives NO answer, and that is red, never "not expected".
#
# THE CONTENT TYPE IS THE CHECK. M1 (measured on dev 2026-11-19): a missing file under /shopping/
# answers 200 with the MAIN app's HTML, so a status proves nothing; and a `.webmanifest` is served with
# no content type at all, which is why the manifest is a `.json`. The existing shell_assets_check cannot
# be reused: it wants a <title> starting "Plane" and at least three assets, so it passes on a missing app
# (the main shell answers) and fails on this small real one. This keys on a marker only the shopping
# shell carries.

# expect_shopping TAG REPO — prints yes or no; returns 1 with the reason when it cannot tell.
expect_shopping() {
  local tag=$1 repo=$2
  [ -n "$tag" ] || { printf 'no image tag'; return 1; }
  git -C "$repo" cat-file -e "${tag}^{commit}" 2>/dev/null \
    || { printf 'image tag %s is not a commit the runner checkout has' "$tag"; return 1; }
  if git -C "$repo" cat-file -e "${tag}:packages/shopping-app/package.json" 2>/dev/null; then printf yes; else printf no; fi
}

# shopping_check BASE — one line of report on stdout; 0 when the app is served, 1 when not. Never dies.
shopping_check() {
  local base=$1 shell assets n a code type missing=""
  shell=$(curl -fsS -m 15 "$base/shopping/") || { printf 'the shell itself did not load'; return 1; }
  grep -q '<meta name="plane-shopping-shell"' <<<"$shell" \
    || { printf 'no shopping marker: the main app shell answered /shopping/'; return 1; }
  assets=$(grep -oE '/shopping/assets/[A-Za-z0-9._-]+\.(js|css)' <<<"$shell" | sort -u || true)
  n=$(grep -c . <<<"$assets" || true)
  # The manifest and an icon are named in the shell too; probed by fixed name so a shell that stopped
  # naming them still has them checked.
  for a in $assets /shopping/manifest.json /shopping/icon-192.png; do
    read -r code type < <(curl -sS -m 15 -o /dev/null -w '%{http_code} %{content_type}\n' "$base$a") || true
    case "$a:$type" in
      *.js:*javascript*|*.css:text/css*|*.json:application/json*|*.png:image/png*) [ "$code" = 200 ] || missing+=" $a=$code" ;;
      *) missing+=" $a=$code/${type%%;*}" ;;
    esac
  done
  # At least one script and one stylesheet: what the build emits today (one of each).
  if grep -q '\.js$' <<<"$assets" && grep -q '\.css$' <<<"$assets" && [ -z "$missing" ]; then
    printf '%s assets, manifest and icon load' "$n"; return 0
  fi
  printf 'assets=%s missing:%s' "$n" "${missing:- none}"; return 1
}

# expect_worker TAG REPO — "yes" when the image's commit has the app's service worker (phase 6, APLANE-64).
# Called after expect_shopping, which already proved the tag is a commit the checkout has.
expect_worker() {
  if git -C "$2" cat-file -e "${1}:packages/shopping-app/src/sw.ts" 2>/dev/null; then printf yes; else printf no; fi
}

# worker_check BASE — what the worker's install does, from outside: sw.js is JavaScript, and every URL in
# its precache list answers 200 with its own type (the shell: HTML with the shopping marker). M1: a missing
# file answers 200 with the main app's page, so a status check passes what the install would refuse —
# and an install that fails leaves phones on the previous version, offline included.
worker_check() {
  local base=$1 out meta body urls u want code type bad="" n=0
  out=$(curl -sS -m 15 -w '\n%{http_code} %{content_type}' "$base/shopping/sw.js") || { printf 'sw.js did not load'; return 1; }
  meta=${out##*$'\n'}; body=${out%$'\n'*}
  read -r code type <<<"$meta"
  [ "$code" = 200 ] && [[ "$type" == *javascript* ]] || { printf 'sw.js answered %s %s' "$code" "${type%%;*}"; return 1; }
  # Any quote style: Vite 8 (Rolldown/Oxc) writes these strings in backticks, and a double-quote-only
  # grep found 0 URLs in a real build (phase 6 audit), while the hand-written fixture passed.
  urls=$(grep -oE "[\"'\`]/shopping/[A-Za-z0-9._/-]*[\"'\`]" <<<"$body" | tr -d "\"'\`" | grep -v '/sw\.js$' | sort -u || true)
  for u in $urls; do
    n=$((n + 1))
    case "$u" in
      */) want=text/html ;;
      *.js) want=javascript ;;
      *.css) want=text/css ;;
      *.json) want=application/json ;;
      *.png) want=image/png ;;
      *) bad+=" $u=unknown-type"; continue ;;
    esac
    # Only the shell's body is read (its marker); binary files would put NUL bytes into a variable.
    if [ "$want" = text/html ]; then
      out=$(curl -sS -m 15 -w '\n%{http_code} %{content_type}' "$base$u") || { bad+=" $u=no-answer"; continue; }
    else
      out=$(curl -sS -m 15 -o /dev/null -w '\n%{http_code} %{content_type}' "$base$u") || { bad+=" $u=no-answer"; continue; }
    fi
    read -r code type <<<"${out##*$'\n'}"
    if [ "$code" != 200 ] || [[ "$type" != *"$want"* ]]; then bad+=" $u=$code/${type%%;*}"; continue; fi
    if [ "$want" = text/html ] && ! grep -q 'name="plane-shopping-shell"' <<<"${out%$'\n'*}"; then bad+=" $u=not-the-shell"; fi
  done
  # The shell, at least one script and one stylesheet: less means the list itself is wrong.
  if [ "$n" -lt 3 ]; then printf 'sw.js precaches %s URLs' "$n"; return 1; fi
  [ -z "$bad" ] || { printf 'precache would fail:%s' "$bad"; return 1; }
  printf 'worker precaches %s URLs, each with its type' "$n"
}

# shopping_gate BASE TAG REPO — the check with its expectation. Prints one line; 0 = pass or skipped.
shopping_gate() {
  local base=$1 tag=$2 repo=$3 expect out wout
  expect=$(expect_shopping "$tag" "$repo") || { printf 'expectation unknown (%s)' "$expect"; return 1; }
  [ "$expect" = yes ] || { printf 'skipped: image %s has no shopping app' "$tag"; return 0; }
  out=$(shopping_check "$base") || { printf 'image %s should serve /shopping/: %s' "$tag" "$out"; return 1; }
  [ "$(expect_worker "$tag" "$repo")" = yes ] || { printf '%s; no worker in %s' "$out" "$tag"; return 0; }
  wout=$(worker_check "$base") || { printf '%s; image %s worker: %s' "$out" "$tag" "$wout"; return 1; }
  printf '%s; %s' "$out" "$wout"
}

# Guard: the dev app container must talk to the dev database, never to prod.
# Reads the container config, so it works whether the container is running or stopped.
assert_dev_targets_dev_db() {
  docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$DEV_AIO" 2>/dev/null \
    | grep '^DATABASE_URL=' | grep -q "@$DEV_DB:5432/" \
    || die "$DEV_AIO DATABASE_URL does not point at $DEV_DB — refusing to continue"
}
