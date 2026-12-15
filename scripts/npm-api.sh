#!/usr/bin/env bash
# NAS Nginx Proxy Manager API from DESK/X13: `scripts/npm-api.sh METHOD /path [json-body]`, e.g.
#   scripts/npm-api.sh GET /nginx/proxy-hosts
#   scripts/npm-api.sh DELETE /nginx/proxy-hosts/29
# Credentials come from secrets/domains.nix (npmAdminEmail / npmAdminPassword, git-crypt) and only ever live inside the
# python process: never on argv, never printed. The admin port is published on the NAS loopback only (127.0.0.1:81,
# AINF-521 2026-10-28), so each call opens a throwaway ssh -L tunnel to it; NPM_BASE overrides (no tunnel then).
set -euo pipefail
cd "$(dirname "$0")/.."
[ $# -ge 2 ] || { echo "usage: $0 METHOD /path [json-body]" >&2; exit 2; }
creds=$(nix eval --json --impure --expr 'let s = import ./secrets/domains.nix; in { e = s.npmAdminEmail; p = s.npmAdminPassword; }')
if [ -z "${NPM_BASE:-}" ]; then
  port=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  ssh -A -o BatchMode=yes -o ExitOnForwardFailure=yes -o ConnectTimeout=10 -N -L "127.0.0.1:$port:127.0.0.1:81" "${NPM_SSH:-akunito@100.64.0.1}" &
  tunnel=$!; trap 'kill $tunnel 2>/dev/null' EXIT
  for _ in $(seq 50); do python3 -I -c "import socket; socket.create_connection(('127.0.0.1',$port),0.2)" 2>/dev/null && break; kill -0 $tunnel 2>/dev/null || { echo "npm-api: ssh tunnel failed" >&2; exit 1; }; sleep 0.2; done
  python3 -I -c "import socket; socket.create_connection(('127.0.0.1',$port),1)" 2>/dev/null || { echo "npm-api: tunnel not ready" >&2; exit 1; }
  NPM_BASE="http://127.0.0.1:$port/api"
fi
NPM_CREDS="$creds" NPM_BASE="$NPM_BASE" python3 -I -c '
import json, os, sys, urllib.request
c = json.loads(os.environ.pop("NPM_CREDS")); base = os.environ["NPM_BASE"]
def call(method, path, body=None, tok=None):
    req = urllib.request.Request(base + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json", **({"Authorization": "Bearer " + tok} if tok else {})})
    try:
        with urllib.request.urlopen(req, timeout=20) as r: return r.status, r.read()
    except urllib.error.HTTPError as e: return e.code, e.read()
st, b = call("POST", "/tokens", {"identity": c["e"], "secret": c["p"]}); del c
if st != 200: sys.exit(f"npm login failed: HTTP {st}")
tok = json.loads(b)["token"]
st, b = call(sys.argv[1].upper(), sys.argv[2], json.loads(sys.argv[3]) if len(sys.argv) > 3 else None, tok)
sys.stdout.write(b.decode() + "\n"); sys.exit(0 if st < 400 else 1)
' "$@"
