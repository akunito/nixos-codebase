#!/usr/bin/env bash
# L7 smoke (APLANE-11): read-only, safe on prod. Usage: l7_smoke.sh prod|dev
#
#   1. L3 config contract for the target
#   2. anonymous: all three SPA shells (web, /god-mode, /spaces) are served and every asset loads
#   3. a 15-minute session for qa-smoke is minted via the Django shell (revoked on exit, always)
#   4. authenticated read-only crawl of the endpoints the web app loads — GET only
#   5. privacy: qa-smoke sees only its own empty QA Smoke project and no work items
#
# The browser half (no error boundary on every route, WebKit + Chromium) joins in P5.
source "$(dirname "$0")/common.sh"

target=${1:-}
case "$target" in
  prod) host=plane.local.akunito.com ;;
  dev) host=plane-dev.local.akunito.com ;;
  *) die "usage: l7_smoke.sh prod|dev" ;;
esac
base=https://$host
slug=akuworkspace

fails=0
pass() { echo "PASS $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }

echo "# L7 smoke — $target"

# 1
if bash "$here/l3_config.sh" "$target" | sed 's/^/  /'; then pass L7-01-config-contract; else fail L7-01-config-contract; fi

# 2
# Each of the three SPAs the AIO image serves: its shell is served and every JS/CSS asset it
# references loads. This is what catches a HALF-COPIED bundle, which is a real failure mode here —
# deployments/aio/community/Dockerfile:37-39 copies web, space and admin out of three separate
# images, and web plus admin are served by Caddy's `file_server` while /spaces is proxied to the
# space Node server.
#
# One function, three literal stage names: before 2026-11-10 (APLANE-45) /god-mode (apps/admin) and
# /spaces (apps/space) had no runtime coverage BEYOND l3_config.sh's L3-08, which asserts that the
# two routes answer 200 + text/html — exactly what a bundle with every asset missing also does, so
# it could not tell a working app from an empty one. L3-08 runs first (inside L7-01), so a 502, an
# auth wall or a redirect still fails there before these stages are reached.
#
# What these stages CANNOT see: a shell that renders an error boundary passes, because the error page
# ships the same assets. "The bundle is intact", not "the app works". L5-80/L5-81 in the fork's E2E
# suite cover that half since 2026-11-10 — but against DEV only, so on prod these three stages are
# still the whole runtime story for /god-mode and /spaces.
#
shell_assets() { # path stage
  # The implementation, and everything measured about it, is common.sh's shell_assets_check — moved
  # there when deploy.sh's verify_served turned out to be a weaker second copy (APLANE-46). Two
  # copies of this logic drifting is the whole reason that ticket exists, so resist re-explaining the
  # regex here: say it once, next to the regex.
  local path=$1 stage=$2 out
  if out=$(shell_assets_check "$base" "$path"); then pass "$stage ($out)"; else fail "$stage $out"; fi
}

shell_assets /          L7-02-spa-shell
shell_assets /god-mode/ L7-02b-admin-shell
shell_assets /spaces/   L7-02c-space-shell
# /shopping/ (APLANE-62): expected or not from the tag of the image running on the target, never from
# what the server answers (common.sh shopping_gate). Its self-test runs first: a broken check passes all.
case "$target" in prod) stack=$PROD_DIR ;; *) stack=$DEV_DIR ;; esac
if ! selftest=$(bash "$here/shopping_selftest.sh" 2>&1); then
  fail "L7-02d-shopping-shell its self-test failed: $(grep FAIL <<<"$selftest" | head -1)"
elif out=$(shopping_gate "$base" "$(image_tag "$stack")" "$GATE_REPO"); then
  pass "L7-02d-shopping-shell ($out)"
else
  fail "L7-02d-shopping-shell $out"
fi
# L7-02e (APLANE-76): the install names say which environment this is (Caddy picks *.dev.json on plane-dev.*):
# prod is always "Plane"/"Shopping"; dev is "-dev" when its image has the dev manifests (an older image after a
# rollback has none, so the fallback answers HTML for them and dev keeps the plain names).
# `|| true`: under common.sh's set -euo pipefail a non-JSON answer (timeout, 5xx, an old image's HTML fallback)
# would end the whole smoke with no FAIL line (audit 2026-11-27, reproduced); an empty name fails the check instead.
manifest_name() { curl -sS -m 15 "$base$1" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("name",""))' 2>/dev/null || true; }
suffix=""
if [ "$target" = dev ] && [ -n "$(manifest_name /manifest.dev.json)" ]; then suffix=-dev; fi
bad=""
for pair in /manifest.json:Plane /site.webmanifest.json:Plane /shopping/manifest.json:Shopping; do
  got=$(manifest_name "${pair%%:*}")
  [ "$got" = "${pair##*:}$suffix" ] || bad+=" ${pair%%:*}=${got:-none}"
done
if [ -z "$bad" ]; then pass "L7-02e-install-names (${suffix:-plain})"; else fail "L7-02e-install-names want ${suffix:-plain}:$bad"; fi

# 3
key=$(bash "$here/smoke-user.sh" "$target" mint | sed -n 's/^SESSION //p')
[ -n "$key" ] || die "could not mint a qa-smoke session (run: run.sh smoke-user $target add)"
revoke() { bash "$here/smoke-user.sh" "$target" revoke >/dev/null 2>&1 || true; }
trap 'revoke; rm -rf "$PT_TMP"' EXIT

jar=$(mkenv)
printf '%s\tFALSE\t/\tTRUE\t0\tsession-id\t%s\n' "$host" "$key" >"$jar"
body=$(mkenv)
get() { curl -sS -o "$body" -w '%{http_code}' -b "$jar" "$base$1"; }
json_ok() { python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$body" 2>/dev/null; }

me=$( [ "$(get /api/users/me/)" = 200 ] && python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["email"])' "$body")
[ "$me" = "qa-smoke@plane-tests.invalid" ] && pass L7-03-session-auth || fail "L7-03-session-auth got '$me'"

[ "$(get "/api/workspaces/$slug/projects/")" = 200 ] || die "projects list failed"
pid=$(python3 -c 'import json,sys; print(" ".join(p["id"] for p in json.load(open(sys.argv[1])) if p["identifier"]=="QSMK"))' "$body")
idents=$(python3 -c 'import json,sys; print(" ".join(sorted(p["identifier"] for p in json.load(open(sys.argv[1])))))' "$body")

# 4 — path|expected status (403 = Plane forbids it for a Guest, which is also a contract)
crawl=(
  "/api/users/me/settings/|200" "/api/users/me/profile/|200" "/api/users/me/workspaces/|200"
  "/api/instances/|200" "/api/workspaces/$slug/|200" "/api/workspaces/$slug/members/|200"
  "/api/workspaces/$slug/views/|200" "/api/workspaces/$slug/sidebar-preferences/|200"
  "/api/workspaces/$slug/states/|200" "/api/workspaces/$slug/labels/|200" "/api/workspaces/$slug/estimates/|200"
  "/api/workspaces/$slug/users/notifications/?type=assigned|200"
  "/api/users/me/workspaces/$slug/project-roles/|200"
  "/api/workspaces/$slug/user-favorites/|403"
  "/api/workspaces/$slug/projects/$pid/|200" "/api/workspaces/$slug/projects/$pid/states/|200"
  "/api/workspaces/$slug/projects/$pid/issue-labels/|200"
  "/api/workspaces/$slug/projects/$pid/issues/?per_page=50&cursor=50:0:0|200"
  "/api/workspaces/$slug/projects/$pid/cycles/|200" "/api/workspaces/$slug/projects/$pid/modules/|200"
  "/api/workspaces/$slug/projects/$pid/pages/|200" "/api/workspaces/$slug/projects/$pid/views/|200"
)
# Inventory (APLANE-64, plan "Prod smoke"): qa-smoke is a guest, and guests get no access, so every
# inventory read is a 403 — only when the running image is expected to have inventory (its tag, as for
# /shopping/). A 404 there means the endpoints are missing from an image that should have them. A guest
# proves the refusal only, never a read of real data: that is phase 9's check as a real member.
if [ "$(expect_shopping "$(image_tag "$stack")" "$GATE_REPO" 2>/dev/null)" = yes ]; then
  crawl+=(
    "/api/workspaces/$slug/inventory/lists/|403" "/api/workspaces/$slug/inventory/shopping-list/|403"
    "/api/workspaces/$slug/inventory/suggestions/?q=a|403" "/api/workspaces/$slug/inventory/preferences/|403"
    "/api/workspaces/$slug/projects/$pid/inventory/lists/|403"
  )
fi
bad=""
for spec in "${crawl[@]}"; do
  path=${spec%|*}; want=${spec##*|}
  code=$(get "$path")
  if [ "$code" != "$want" ]; then bad+=" $path=$code"
  elif [ "$code" = 200 ] && ! json_ok; then bad+=" $path=invalid-json"; fi
done
[ -z "$bad" ] && pass "L7-04-read-only-crawl (${#crawl[@]} endpoints)" || fail "L7-04-read-only-crawl$bad"

# 5
[ "$idents" = QSMK ] && pass "L7-05-sees-only-own-project" || fail "L7-05-sees-only-own-project sees: $idents"
get "/api/workspaces/$slug/issues/?per_page=50&cursor=50:0:0" >/dev/null
n=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d.get("results", d); print(len(r) if isinstance(r, list) else sum(len(v.get("results", [])) for v in r.values()))' "$body" 2>/dev/null || echo "?")
[ "$n" = 0 ] && pass "L7-06-no-work-items-visible" || fail "L7-06-no-work-items-visible sees $n"

# revoke explicitly so the result is checked, then the trap is a no-op
left=$(bash "$here/smoke-user.sh" "$target" revoke | sed -n 's/^OK revoked //p')
[ "${left:-0}" -ge 1 ] && pass "L7-07-session-revoked" || fail "L7-07-session-revoked ($left)"
[ "$(get /api/users/me/)" = 401 ] && pass "L7-08-revoked-session-rejected" || fail "L7-08-revoked-session-rejected"

if [ "$fails" -eq 0 ]; then echo "L7 smoke ($target): OK"; else echo "L7 smoke ($target): $fails FAILED" >&2; exit 1; fi
