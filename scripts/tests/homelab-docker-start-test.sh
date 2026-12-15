#!/usr/bin/env bash
# Tests of scripts/homelab-docker-start.sh (unit homelab-docker) with fake docker / docker-compose / sleep.
#   late       the daemon answers after a few polls: every stack starts, in order, exit 0 (2026-12-03 reboot: portfolio and
#              plane started before the rootless daemon had its socket and stayed down)
#   retry      a stack that fails once starts on the retry: exit 0; one that keeps failing: the others start, exit 1 naming it
#   never      the daemon never answers: bounded wait, stacks tried anyway, exit 1
# Usage: scripts/tests/homelab-docker-start-test.sh   (exit 0 = all pass; BODY=path tests another body)
# shellcheck disable=SC2016 # the stubs' bodies expand when they run, not here
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
body=${BODY:-$here/scripts/homelab-docker-start.sh}
W=$(mktemp -d "${TMPDIR:-/tmp}/homelab-docker-start-test.XXXXXX"); export W
trap 'rm -rf "$W"' EXIT
pass=0; fail=0
ok() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL $1: got '$2' want '$3'"; echo "       last run: $(tail -3 "$W/out" 2>/dev/null | tr '\n' '|')"; fi; }
fake() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$W/bin/$1"; chmod +x "$W/bin/$1"; }
REAL_PATH=$PATH
setup() {
    rm -rf "${W:?}"/*; mkdir -p "$W/bin"
    # docker info fails $W/info_fails times (-1 = always); compose up of <stack> fails $W/fail_<stack> times (-1 = always)
    fake docker 'n=$(cat "$W/info_fails" 2>/dev/null || echo 0); echo info >>"$W/calls"; [ "$n" = -1 ] && exit 1; [ "$n" -gt 0 ] && { echo $((n-1)) >"$W/info_fails"; exit 1; }; exit 0'
    fake docker-compose 'st=$(basename "$(dirname "$2")"); echo "up $st" >>"$W/calls"; n=$(cat "$W/fail_$st" 2>/dev/null || echo 0)
[ "$n" = -1 ] && { echo "failed to connect to the docker API" >&2; exit 1; }; [ "$n" -gt 0 ] && { echo $((n-1)) >"$W/fail_$st"; exit 1; }; exit 0'
    fake sleep 'echo "sleep $1" >>"$W/calls"'
}
run() { env PATH="$W/bin:$REAL_PATH" HOMELAB_DOCKER=docker HOMELAB_COMPOSE=docker-compose HOMELAB_DOCKER_WAIT=20 bash "$body" "$W/h" portfolio:portfolio plane:plane nextcloud:nextcloud >"$W/out" 2>&1; echo $?; }
ups() { grep '^up ' "$W/calls" | cut -d' ' -f2 | tr '\n' ' '; }

echo "== late"
setup; echo 3 >"$W/info_fails"
ok "exit 0" "$(run)" 0
ok "waited for the daemon before the first stack" "$(head -5 "$W/calls" | tr '\n' ',')" "info,sleep 2,info,sleep 2,info,"
ok "every stack once, in order" "$(ups)" "portfolio plane nextcloud "
ok "says so" "$(grep -c 'All homelab docker stacks started' "$W/out")" 1

echo "== retry"
setup; echo 1 >"$W/fail_plane"
ok "a stack that fails once: exit 0" "$(run)" 0
ok "retried after the others, once" "$(ups)" "portfolio plane nextcloud plane "
ok "the retry waits first" "$(grep -c '^sleep 15$' "$W/calls")" 1
setup; echo -1 >"$W/fail_plane"
ok "a stack that keeps failing: exit 1" "$(run)" 1
ok "the others still start, the bad one tried twice" "$(ups)" "portfolio plane nextcloud plane "
ok "names it" "$(grep -c 'still down after the retry: plane$' "$W/out")" 1

echo "== never"
setup; echo -1 >"$W/info_fails"; echo -1 >"$W/fail_portfolio"; echo -1 >"$W/fail_plane"; echo -1 >"$W/fail_nextcloud"
ok "daemon never answers: exit 1" "$(run)" 1
ok "bounded wait (20 s = 10 polls), twice" "$(grep -c '^sleep 2$' "$W/calls")" 20
ok "stacks tried anyway, each twice" "$(ups)" "portfolio plane nextcloud portfolio plane nextcloud "

echo "passed $pass, failed $fail"
[ "$fail" = 0 ]
