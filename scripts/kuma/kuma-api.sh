#!/usr/bin/env bash
# Run scripts/kuma/kuma_api.py against VPS_PROD's Uptime Kuma (AINF-565, 2026-11-22). From DESK/X13 with the portfolio
# repo unlocked: the JWT is read from ~/Projects/portfolio/.env.prod (KUMA_2_JWT_TOKEN = VPS Kuma; KUMA_1 is the old home
# Kuma), sent over ssh stdin into a 0600 file in /dev/shm on the VPS, removed on exit; never on argv or screen.
# The status.local vhost is behind tinyauth, so the API is reached from inside Kuma's network namespace instead.
# usage: scripts/kuma/kuma-api.sh list | add-http NAME URL CODES [INTERVAL] [like=ID] [description=...] | pause ID | resume ID
set -euo pipefail
ENVF=${KUMA_ENV_FILE:-$HOME/Projects/portfolio/.env.prod}
PY=$(dirname "$(readlink -f "$0")")/kuma_api.py
jwt=$(grep -E '^KUMA_2_JWT_TOKEN=' "$ENVF" | cut -d= -f2-) || { echo "KUMA_2_JWT_TOKEN not found in $ENVF (git-crypt locked?)" >&2; exit 1; }
args=$(printf '%q ' "$@")
{ printf 'KUMA_JWT=%s\n' "$jwt"; printf '%s\n' '__SCRIPT__'; cat "$PY"; } | ssh -p 56777 akunito@100.64.0.6 "
  set -e; umask 077; d=\$(mktemp -d -p /dev/shm); trap 'rm -rf \$d' EXIT
  cat > \$d/in; sed '/^__SCRIPT__\$/,\$d' \$d/in > \$d/env; sed '1,/^__SCRIPT__\$/d' \$d/in > \$d/k.py; rm -f \$d/in
  docker run --rm --network container:uptime-kuma --env-file \$d/env -v \$d/k.py:/k.py:ro python:3.13-slim \
    sh -c 'pip install -q --disable-pip-version-check --root-user-action=ignore uptime-kuma-api==1.2.1 >/dev/null 2>&1 && exec python /k.py \"\$@\"' _ $args"
