#!/usr/bin/env bash
# homelab-docker-start.sh — bring the homelab compose stacks up at boot (system/app/homelab-docker.nix, unit homelab-docker).
#   homelab-docker-start.sh HOMELAB_DIR NAME:PATH…      (in order; PATH is relative to HOMELAB_DIR)
# Incident 2026-12-03 19:51 (VPS reboot): the unit runs After user@1000.service, which does not wait for the user's
# rootless docker.service. portfolio and plane (the first two) got "failed to connect to the docker API at
# unix:///run/user/1000/docker.sock ... no such file or directory" at 19:51:29, the daemon answered at 19:51:38, the rest
# started, the unit still went active, and Plane prod + the portfolio stayed down 33 min. So: wait for the daemon (bounded),
# retry every failed stack once after waiting again, and exit 1 when one is still down (failed unit → alert).
# HOMELAB_DOCKER / HOMELAB_COMPOSE (binaries), HOMELAB_DOCKER_WAIT (s, default 120), HOMELAB_RETRY_SLEEP (s, default 15):
# set by the unit; overridden by scripts/tests/homelab-docker-start-test.sh.
set -u
DIR=${1:?homelab dir}; shift
DOCKER=${HOMELAB_DOCKER:-docker}; COMPOSE=${HOMELAB_COMPOSE:-docker-compose}
WAIT=${HOMELAB_DOCKER_WAIT:-120}; RETRY_SLEEP=${HOMELAB_RETRY_SLEEP:-15}

# counted in 2-s polls, not wall time: the budget holds whatever sleep does
wait_daemon() {
    local i=0
    until "$DOCKER" info >/dev/null 2>&1; do
        [ $((i * 2)) -ge "$WAIT" ] && { echo "docker daemon (${DOCKER_HOST:-default socket}) not answering after ${WAIT}s"; return 1; }
        sleep 2; i=$((i + 1))
    done
    [ "$i" = 0 ] || echo "docker daemon answering after ~$((i * 2))s"
}
up() { "$COMPOSE" -f "$DIR/$1/docker-compose.yml" up -d; }

echo "Starting homelab docker stacks..."
wait_daemon || echo "starting the stacks anyway"
FAILED=()
for s in "$@"; do
    echo "Starting ${s%%:*} stack..."
    up "${s#*:}" || { echo "WARNING: ${s%%:*} stack failed to start"; FAILED+=("$s"); }
done
STILL=""
if [ ${#FAILED[@]} -gt 0 ]; then
    echo "retrying once in ${RETRY_SLEEP}s:$(for s in "${FAILED[@]}"; do printf ' %s' "${s%%:*}"; done)"
    sleep "$RETRY_SLEEP"
    wait_daemon || true
    for s in "${FAILED[@]}"; do
        echo "Starting ${s%%:*} stack again..."
        up "${s#*:}" || STILL+=" ${s%%:*}"
    done
fi
if [ -n "$STILL" ]; then echo "ERROR: these stacks are still down after the retry:$STILL"; exit 1; fi
echo "All homelab docker stacks started."
