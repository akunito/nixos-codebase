#!/usr/bin/env bash
# deploy.sh (AINF-578) — the one way to change Baby Buddy's image on VPS_PROD. Run from DESK or X13.
# usage: scripts/babybuddy/deploy.sh <X.Y.Z-akuN|stock|check> [--migrates] [--inject-fail smoke|signal]
# Copies deploy-remote.sh to a run directory on the VPS and starts it detached; this side only follows its log (also saved in
# ~/.local/state/babybuddy-deploy/ here). Ctrl-C here does NOT stop the deploy. The remote side (any hour: no
# time-of-day gate since 2026-11-24) dumps the database, swaps the image line in ~/.homelab/babybuddy/docker-compose.yml, waits for
# health, runs the smokes and rolls back by itself on any failure or TERM. Exit: 0 deployed, 1 rolled back, 2 refused,
# 3 PROD BROKEN or AT RISK (check: 0 green, 3 red), 4 this side stopped following (the deploy goes on: read the remote log), other (127, 137, 255…) =
# the remote script died or ssh failed: read the remote log and look at prod.
# --inject-fail exercises the rollback path (daytime drill). --migrates: the release ships migrations (rehearsed on a dump).
# Images come from tools/akunito/build.sh + release.sh in ~/Projects/babybuddy.
set -euo pipefail
[ $# -ge 1 ] || { sed -n 3,9p "$0"; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
vps=(ssh -A -p 56777 -o ConnectTimeout=20 -o ServerAliveInterval=15 akunito@100.64.0.6)
ts=$(date +%Y%m%dT%H%M%S)
mkdir -p "$HOME/.local/state/babybuddy-deploy"
log=$HOME/.local/state/babybuddy-deploy/$ts-$1.log
rdir=.local/state/babybuddy-deploy/run-$ts-$$
args=$(printf '%q ' "$@")
"${vps[@]}" "mkdir -p $rdir && cat > $rdir/deploy-remote.sh" < "$here/deploy-remote.sh"
"${vps[@]}" "cd $rdir && setsid bash -c 'bash ./deploy-remote.sh $args > log 2>&1; echo \$? > done' > /dev/null 2>&1 < /dev/null &"
echo "== deploy started on the VPS in ~/$rdir (log here: $log)" | tee "$log"
shown=0 code=""
for ((i = 0; i < 400; i++)); do  # 20 min: two 240 s waits plus smokes and compose ups
  sleep 3
  out=$("${vps[@]}" "cat $rdir/log 2>/dev/null; echo ___; cat $rdir/done 2>/dev/null" 2>/dev/null) || continue
  body=${out%%___*}; code=$(printf '%s' "${out##*___}" | tr -d '[:space:]')
  total=$(printf '%s' "$body" | wc -l)
  if [ "$total" -gt "$shown" ]; then printf '%s\n' "$body" | sed -n "$((shown + 1)),${total}p" | tee -a "$log"; shown=$total; fi
  [ -n "$code" ] && break
done
[ -n "$code" ] || { echo "== still running after 20 min — follow ~/$rdir/log on the VPS" | tee -a "$log"; exit 4; }
echo "== remote exit $code" | tee -a "$log"
exit "$code"
