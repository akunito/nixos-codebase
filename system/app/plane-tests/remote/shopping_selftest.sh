#!/usr/bin/env bash
# Self-test of shopping_gate (common.sh), the three cases the plan requires plus the unknown tag, and (phase 6)
# the worker's precache: good, sw.js missing, one precached file missing, an image without a worker:
#   expected + app missing → red;  expected + app present → green;  not expected → skipped;
#   tag the checkout lacks → red (M12: never "not expected").
# The fixture server answers a missing file with the MAIN shell and 200, as the real one does (M1), so
# "missing" here is the real failure mode, not a 404 the real server never sends.
# Prints PASS/FAIL lines; exits 1 on any failure. Needs git, python3, curl; no network.
set -euo pipefail
source "$(dirname "$0")/common.sh"

tmp=$(mktemp -d)
pids=()
cleanup() { for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done; rm -rf "$tmp"; }
trap cleanup EXIT

repo=$tmp/repo
git init -q "$repo"
git -C "$repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m without
without=$(git -C "$repo" rev-parse --short HEAD)
mkdir -p "$repo/packages/shopping-app"
echo '{}' >"$repo/packages/shopping-app/package.json"
git -C "$repo" add -A
git -C "$repo" -c user.email=t@t -c user.name=t commit -q -m with
with=$(git -C "$repo" rev-parse --short HEAD)
mkdir -p "$repo/packages/shopping-app/src"
echo '// worker' >"$repo/packages/shopping-app/src/sw.ts"
git -C "$repo" add -A
git -C "$repo" -c user.email=t@t -c user.name=t commit -q -m with-worker
withworker=$(git -C "$repo" rev-parse --short HEAD)

# Two sites: one without the app (every /shopping/ path falls back to the main shell), one with it.
mkdir -p "$tmp/absent" "$tmp/present/shopping/assets"
main='<!doctype html><html><head><title>Plane</title><script src="/assets/a.js"></script></head></html>'
printf '%s' "$main" >"$tmp/absent/index.html"
printf '%s' "$main" >"$tmp/present/index.html"
cat >"$tmp/present/shopping/index.html" <<'HTML'
<!doctype html><html><head><meta name="plane-shopping-shell" content="1">
<script type="module" src="/shopping/assets/index-x1.js"></script>
<link rel="stylesheet" href="/shopping/assets/index-y2.css"></head><body></body></html>
HTML
echo 'console.log(1)' >"$tmp/present/shopping/assets/index-x1.js"
echo 'body{}' >"$tmp/present/shopping/assets/index-y2.css"
echo '{}' >"$tmp/present/shopping/manifest.json"
printf '\x89PNG\r\n' >"$tmp/present/shopping/icon-192.png"
printf '\x89PNG\r\n' >"$tmp/present/shopping/icon-512.png"
# The worker in the shape Vite 8 writes it (checked against a real build, 2026-11-20): minified, every
# string in backticks, the precache list as an array of them.
cat >"$tmp/present/shopping/sw.js" <<'JS'
(function(){var L=`plane-shopping-`,A=[`/shopping/`,`/shopping/assets/index-x1.js`,`/shopping/assets/index-y2.css`,`/shopping/icon-192.png`,`/shopping/icon-512.png`,`/shopping/manifest.json`];var S=`/shopping/`;})();
JS

# Sets PORT and records the server's pid in the PARENT shell: called as $(serve …) it ran in a subshell,
# `pids` stayed empty and every run left two servers behind (phase 4 audit).
serve() { # root
  local root=$1 port
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  python3 -I - "$root" "$port" >/dev/null 2>&1 <<'PY' &
import http.server, os, sys
root, port = sys.argv[1], int(sys.argv[2])
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **k): super().__init__(*a, directory=root, **k)
    def send_head(self):
        path = self.translate_path(self.path)
        if os.path.isdir(path): path = os.path.join(path, "index.html")
        if not os.path.exists(path): self.path = "/index.html"  # SPA fallback: main shell, 200
        return super().send_head()
    def guess_type(self, path):
        if path.endswith(".json"): return "application/json"
        if path.endswith(".js"): return "text/javascript"
        return super().guess_type(path)
http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
PY
  pids+=($!)
  for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$port/" && break; sleep 0.1; done
  PORT=$port
}
serve "$tmp/absent"
absent=http://127.0.0.1:$PORT
serve "$tmp/present"
present=http://127.0.0.1:$PORT

fails=0
expect() { # name want(0|1) base tag
  local name=$1 want=$2 out rc=0
  out=$(shopping_gate "$3" "$4" "$repo") || rc=$?
  if [ "$rc" = "$want" ]; then echo "PASS shopping-selftest $name ($out)"; else echo "FAIL shopping-selftest $name rc=$rc ($out)"; fails=$((fails + 1)); fi
}
expect expected-but-missing 1 "$absent" "$with"
expect expected-and-present 0 "$present" "$with"
expect not-expected-skipped 0 "$absent" "$without"
expect unknown-tag-is-red 1 "$present" deadbee
# Phase 6: an image with the worker has its precache checked as the install would.
expect worker-precache-good 0 "$present" "$withworker"
mv "$tmp/present/shopping/sw.js" "$tmp/present/shopping/sw.gone"
expect worker-missing-is-red 1 "$present" "$withworker"
expect no-worker-in-image-is-not-checked 0 "$present" "$with"
mv "$tmp/present/shopping/sw.gone" "$tmp/present/shopping/sw.js"
# A file only the precache list names (shopping_check never probes icon-512): the worker check alone sees it.
mv "$tmp/present/shopping/icon-512.png" "$tmp/present/shopping/icon-512.gone"
expect worker-precache-entry-falls-back-to-html 1 "$present" "$withworker"
mv "$tmp/present/shopping/icon-512.gone" "$tmp/present/shopping/icon-512.png"
# A broken asset type (the fallback page where the stylesheet should be) is red too.
mv "$tmp/present/shopping/assets/index-y2.css" "$tmp/present/shopping/assets/gone.css"
expect asset-falls-back-to-html 1 "$present" "$with"
[ "$fails" = 0 ]
