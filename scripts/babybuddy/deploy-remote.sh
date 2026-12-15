#!/usr/bin/env bash
# deploy-remote.sh (AINF-578) — the VPS half of scripts/babybuddy/deploy.sh. Copied into a run directory on VPS_PROD and
# started detached (setsid, all streams redirected), so a dropped ssh or a suspended laptop cannot stop it between the swap
# and the rollback: the whole sequence, smokes included, runs here under one lock. TERM and HUP roll back; INT is ignored
# (a background job of a non-interactive shell starts with SIGINT ignored, and bash cannot trap a signal ignored on entry).
# SIGKILL, the OOM killer or a reboot cannot be trapped: the in-flight marker below then makes the next deploy refuse until
# a person has looked (the compose file may name an image that never passed the smoke; the boot unit would start it).
# usage: deploy-remote.sh <X.Y.Z-akuN|stock|check> [--migrates] [--inject-fail smoke|signal]
# No time-of-day gate (Diego 2026-11-24: when he says go, deploy at any hour); --night is still accepted and ignored.
# exit: 0 deployed, 1 rolled back (smoke green on the previous image), 2 refused (nothing changed), 3 PROD BROKEN
set -uo pipefail
export LC_ALL=C
STACK=$HOME/.homelab/babybuddy COMPOSE=$HOME/.homelab/babybuddy/docker-compose.yml
INFLIGHT=$HOME/.homelab/babybuddy/.deploy-inflight
STOCK=localhost/babybuddy-stock:v2.11.0-ls261
STOCK_ID=sha256:fbf1c3e0145747844efdcdd19cd46c83fa75eb3af73078a21074892180273218
REL=$HOME/.local/state/babybuddy-aku/releases
DUMPS=$HOME/.local/state/babybuddy-deploy/dumps
HOSTNAME_BB=babybuddy.local.akunito.com
run=$(cd "$(dirname "$0")" && pwd)
ver=${1:-} night=false migrates=false inject=""
shift || true
while [ $# -gt 0 ]; do
  case $1 in
    --night) night=true ;; --migrates) migrates=true ;;
    --inject-fail) case ${2:-} in smoke|signal) inject=$2; shift ;; *) echo "--inject-fail takes smoke or signal"; exit 2 ;; esac ;;
    *) echo "unknown option $1"; exit 2 ;;
  esac
  shift
done
say() { echo "[$(date +%T)] $*"; }
die() { say "REFUSED: $*"; exit 2; }
swapped=false finished=false
T() { timeout "$@"; }   # every docker call and pg_dump are bounded (curl has --max-time): a stalled dockerd or disk must end in a rollback, not a hang

# ---------- guards (nothing changed yet) ----------
[ -n "$ver" ] || die "no version"
checkonly=false; [ "$ver" = check ] && checkonly=true
$checkonly || [ ! -e "$INFLIGHT" ] || die "$INFLIGHT exists: an earlier deploy was killed after the swap. Check what runs, restore $(cat "$INFLIGHT") if needed, then remove the marker"
h=$(TZ=Europe/Warsaw date +%H) dow=$(TZ=Europe/Warsaw date +%u) hm=$(TZ=Europe/Warsaw date +%H%M)
# autoSystemDeploy runs Fridays 17:00 here and restarts docker (autoUpgradeRestartDocker).
! $checkonly && [ "$dow" = 5 ] && [ $((10#$hm)) -ge 1630 ] && [ $((10#$hm)) -lt 1800 ] && die "Friday 16:30-18:00: the scheduled dotfiles deploy restarts docker"
other_deploy() {
  local u st p
  # a running oneshot is "activating" (is-active says no), and the lock's pid is root's (kill -0 as akunito = EPERM)
  for u in autoSystemDeploy.service autoSystemDeploy-now.service; do
    st=$(systemctl show -p ActiveState --value "$u" 2>/dev/null)
    case $st in active|activating|reloading) echo "$u $st"; return 0 ;; esac
  done
  p=$(cat "$HOME/.dotfiles/.git/deploy.lock" 2>/dev/null)
  [ -n "$p" ] && [ -d "/proc/$p" ] && { echo "dotfiles deploy.lock held by pid $p"; return 0; }
  pgrep -af '[i]nstall.sh /home|[d]otfiles-deploy|[a]utoSystemDeploy.sh' | head -1 | grep . && return 0
  return 1
}
exec 9>"$STACK/.deploy.lock"
flock -n 9 || die "another deploy holds $STACK/.deploy.lock"
if ! $checkonly; then o=$(other_deploy) && die "a dotfiles deploy runs on this host ($o)"; fi
if $checkonly; then ref=check want=none
elif [ "$ver" = stock ]; then ref=$STOCK want=$STOCK_ID
else
  [[ $ver =~ ^[0-9]+\.[0-9]+\.[0-9]+-aku[0-9]+$ ]] || die "version must be X.Y.Z-akuN or stock"
  ref=localhost/babybuddy-aku:$ver
  want=$(sed -n 's/^image_id=//p' "$REL/$ver" 2>/dev/null)
  [ -n "$want" ] || die "no release record $REL/$ver (release.sh)"
fi
if ! $checkonly; then
  have=$(T 30 docker image inspect -f '{{.Id}}' "$ref" 2>/dev/null) || die "$ref is not on this host"
  [ "$have" = "$want" ] || die "$ref is $have, the record says $want"
fi
[ "$(grep -c '^    image: ' "$COMPOSE")" = 1 ] || die "expected exactly one '    image:' line in $COMPOSE"
grep -q '^    pull_policy: never$' "$COMPOSE" || die "$COMPOSE lacks 'pull_policy: never'"
cur_ref=$(sed -n 's/^    image: //p' "$COMPOSE")
cur_id=$(T 30 docker inspect -f '{{.Image}}' babybuddy 2>/dev/null) || die "container babybuddy does not exist"
[ "$(T 30 docker inspect -f '{{.State.Running}}' babybuddy)" = true ] || die "container babybuddy is not running (fix prod first)"
[ "$cur_id" != "$want" ] || die "babybuddy already runs $ref ($want)"
$checkonly || {
# The file must describe what runs: its image resolves to the running image and its config hash is the container's, so a
# saved-but-never-applied hand edit is not deployed (and kept by a rollback) unnoticed.
[ "$(T 30 docker image inspect -f '{{.Id}}' "$cur_ref" 2>/dev/null)" = "$cur_id" ] || die "compose names $cur_ref, which is not the running image $cur_id"
running_hash=$(T 30 docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' babybuddy)
file_hash=$(cd "$STACK" && T 60 docker compose config --hash babybuddy 2>/dev/null | awk '$1 == "babybuddy" {print $2}')
[ -n "$file_hash" ] && [ "$file_hash" = "$running_hash" ] || die "compose file differs from the running container's config (hash $file_hash vs $running_hash): apply or revert the hand edit first"
prev_name="" cur_ver=""
[ "$cur_id" = "$STOCK_ID" ] && prev_name=$STOCK cur_ver=stock
for f in "$REL"/*; do [ -f "$f" ] && [ "${f%.mig}" = "$f" ] && grep -qx "image_id=$cur_id" "$f" && cur_ver=$(sed -n 's/^version=//p' "$f") && prev_name=localhost/babybuddy-aku:$cur_ver; done
# Migrations: the image runs `migrate` on every start. Compare the migration files (path + hash) of what runs with the
# target's, in both directions. Only evolution/ (our own app: own tables, FKs without constraints, plan invariant 1) can be
# undone by swapping the image back; any other app's migration means the way back is the dump.
[ -n "$cur_ver" ] || die "the running image ($cur_id) is neither stock nor a recorded release: cannot tell its migrations"
[ -f "$REL/$cur_ver.mig" ] && [ -f "$REL/$ver.mig" ] || die "migration list missing ($REL/$cur_ver.mig or $REL/$ver.mig)"
mig_diff=$(diff <(sort "$REL/$cur_ver.mig") <(sort "$REL/$ver.mig") | sed -n 's/^[<>] //p' | cut -f1 | sort -u)
mig_upstream=$(grep -v '^evolution/' <<<"$mig_diff" || true)
if [ -n "$mig_diff" ]; then
  say "migration files differ between $cur_ver and $ver:"; sed 's/^/  /' <<<"$mig_diff"
  $migrates || die "rehearse on a copy of the latest dump, then rerun with --migrates"
fi
}
$checkonly || say "deploy $ref ($want) over $cur_ref ($cur_id)"

# ---------- smoke (after the swap and after a rollback) ----------
smoke() { # $1 = image id that must be running
  local fails=0 code out logs token
  chk() { if [ -n "$3" ] && [ "$2" = "$3" ]; then say "  ok   $1 = $3"; else say "  FAIL $1 = '$2' (want '$3')"; fails=$((fails + 1)); fi; }
  chk "running image" "$(T 30 docker inspect -f '{{.Image}}' babybuddy 2>/dev/null)" "$1"
  out=$(T 120 docker exec -w /app/www/public -e DJANGO_SETTINGS_MODULE=babybuddy.settings.base babybuddy python3 manage.py shell -c '
from django.contrib.auth.models import User
from rest_framework.authtoken.models import Token
from core.models import Child
print("CHECK", User.objects.filter(username="admin").exists(), Token.objects.filter(user__is_superuser=True).count(), Child.objects.count())
t = Token.objects.filter(user__username="claude-akunito").first()
print("TOKEN", t.key if t else "")
print("PTZ", " ".join(u.settings.timezone for u in User.objects.filter(username__in=("akunito", "Aga")).order_by("username")))
c = Child.objects.order_by("id").first()
print("SLUG", c.slug if c else "")
# parents (phase 10): a malformed EVOLUTION_PARENTS only degrades the page to usernames, so the smoke checks it here
import os
try:
    from evolution.conf import _parse_parents
except ImportError:
    print("PARENTS absent")
else:
    try:
        print("PARENTS", ",".join(sorted(set(_parse_parents(os.environ.get("EVOLUTION_PARENTS", "")).values()))) or "none")
    except Exception:
        print("PARENTS malformed")
# evolution perms per account: required ones present and nothing outside the allowed set (phase 5 API for the MCP
# accounts; phase 8 vomits for the phones, which log them from the app, and view/add for the MCP accounts)
mcp_req = {"evolution.view_evolution", "evolution.view_target", "evolution.add_target"}
mcp_ok = mcp_req | {"evolution.view_vomit", "evolution.add_vomit"}
phone_ok = {"evolution.view_vomit", "evolution.add_vomit", "evolution.delete_vomit"}
for n, req, allowed in (("claude-akunito", mcp_req, mcp_ok), ("claude-aga", mcp_req, mcp_ok), ("akunito-pixel", set(), phone_ok), ("aga-phone", set(), phone_ok)):
    u = User.objects.filter(username=n).first()
    have = {p for p in u.get_all_permissions() if p.startswith("evolution.")} if u else None
    print("EVP", n, "missing-user" if u is None else "ok" if req <= have <= allowed else "bad:" + ",".join(sorted(have ^ (have & allowed) | (req - have))))' 2>&1)
  chk "user admin exists" "$(sed -n 's/^CHECK \([A-Za-z]*\) .*/\1/p' <<<"$out")" False
  chk "superuser tokens" "$(sed -n 's/^CHECK [A-Za-z]* \([0-9]*\) .*/\1/p' <<<"$out")" 0
  chk "children" "$( [ "$(sed -n 's/^CHECK [A-Za-z]* [0-9]* \([0-9]*\)$/\1/p' <<<"$out")" -ge 1 ] 2>/dev/null && echo ">=1" || echo none)" ">=1"
  token=$(sed -n 's/^TOKEN //p' <<<"$out")
  local parents; parents=$(sed -n 's/^PARENTS //p' <<<"$out")
  [ "$parents" = absent ] || chk "EVOLUTION_PARENTS parents" "$parents" "Aga,Diego"
  chk "sqlite fallback" "$(T 30 docker exec babybuddy sh -c 'test -e /config/data/db.sqlite3 && echo present || echo absent')" absent
  chk "inner nginx conf" "$(T 30 docker exec babybuddy sha256sum /config/nginx/site-confs/default.conf | cut -d' ' -f1)" "$nginx_hash"
  local R=(--max-time 30 --resolve "$HOSTNAME_BB:443:100.64.0.6" -s -o /dev/null -w '%{http_code}') B=https://$HOSTNAME_BB
  chk "nginx /" "$(curl "${R[@]}" "$B/")" 302
  chk "nginx / goes to the gate" "$(curl --max-time 30 --resolve "$HOSTNAME_BB:443:100.64.0.6" -s -o /dev/null -w '%{redirect_url}' "$B/" | cut -d/ -f3)" tinyauth-vps.local.akunito.com
  for p in /api/ /api/auth/login/ /media/x.jpg /user/settings/ /api/profile; do chk "nginx $p" "$(curl "${R[@]}" "$B$p")" 403; done
  chk "nginx multipart on /api/" "$(curl "${R[@]}" -F a=b "$B/api/feedings/")" 415
  chk "nginx long Accept" "$(curl "${R[@]}" -H "Accept: $(head -c 300 /dev/zero | tr '\0' a)" "$B/api/")" 400
  if [ -n "$token" ]; then
    code=$(umask 077; printf 'header = "Authorization: Token %s"\n' "$token" | curl -K - --max-time 30 --resolve "$HOSTNAME_BB:443:100.64.0.6" -s -o "$run/children.json" -w '%{http_code}' "$B/api/children/")
    chk "API /api/children/ with the MCP account" "$code" 200
    chk "API children count" "$(python3 -I -c 'import json,sys; print(">=1" if json.load(open(sys.argv[1])).get("count",0) >= 1 else "none")' "$run/children.json" 2>/dev/null)" ">=1"
    rm -f "$run/children.json"
  else chk "token of claude-akunito" missing present; fi
  # Evolution (AINF-578 phase 2+), only when the running image has the app (a rollback to stock/aku1 does not):
  # one timezone for everything, the parents on it, the page rendering with its figure (inner nginx, as akunito).
  if T 30 docker exec babybuddy test -d /app/www/public/evolution; then
    local tzv; tzv=$(T 30 docker exec babybuddy printenv EVOLUTION_TIME_ZONE)
    chk "EVOLUTION_TIME_ZONE in the container" "$tzv" Europe/Warsaw
    chk "parents' timezone = EVOLUTION_TIME_ZONE" "$(sed -n 's/^PTZ //p' <<<"$out")" "$tzv $tzv"
    local slug; slug=$(sed -n 's/^SLUG //p' <<<"$out")
    chk "Evolution page renders its figure" "$(T 60 docker exec babybuddy curl -s --max-time 30 -H "Host: $HOSTNAME_BB" -H 'Remote-User: akunito' -H 'X-Forwarded-Proto: https' "http://127.0.0.1:8000/children/$slug/evolution/" | grep -c 'id="evolution-data"')" 1
    if T 30 docker exec babybuddy test -f /app/www/public/evolution/templates/evolution/card_24h.html; then
      chk "24 h card on the child dashboard (rendered, not the error line)" "$(T 60 docker exec babybuddy curl -s --max-time 30 -H "Host: $HOSTNAME_BB" -H 'Remote-User: akunito' -H 'X-Forwarded-Proto: https' "http://127.0.0.1:8000/children/$slug/dashboard/" | grep -c 'in the last 24 h</strong>')" 1
    fi
    if T 30 docker exec babybuddy test -f /app/www/public/evolution/templates/evolution/report.html; then
      chk "Report (EN) renders" "$(T 60 docker exec babybuddy curl -s --max-time 30 -H "Host: $HOSTNAME_BB" -H 'Remote-User: akunito' -H 'X-Forwarded-Proto: https' "http://127.0.0.1:8000/children/$slug/evolution/report/" | grep -c 'id="report-data"')" 1
      chk "Report has no empty section heading" "$(T 60 docker exec babybuddy curl -s --max-time 30 -H "Host: $HOSTNAME_BB" -H 'Remote-User: akunito' -H 'X-Forwarded-Proto: https' "http://127.0.0.1:8000/children/$slug/evolution/report/" | grep -c '<h2></h2>')" 0
      if T 30 docker exec babybuddy grep -q '^PL_APPROVED = False' /app/www/public/evolution/i18n.py; then
        chk "Report in Polish off until proofread" "$(T 60 docker exec babybuddy curl -s -o /dev/null -w '%{http_code}' --max-time 30 -H "Host: $HOSTNAME_BB" -H 'Remote-User: akunito' -H 'X-Forwarded-Proto: https' "http://127.0.0.1:8000/children/$slug/evolution/report/?lang=pl")" 404
      else
        chk "Report (PL) renders" "$(T 60 docker exec babybuddy curl -s --max-time 30 -H "Host: $HOSTNAME_BB" -H 'Remote-User: akunito' -H 'X-Forwarded-Proto: https' "http://127.0.0.1:8000/children/$slug/evolution/report/?lang=pl" | grep -c -e '<html lang="pl">' -e 'id="report-data"')" 2
      fi
    fi
    if T 30 docker exec babybuddy test -f /app/www/public/evolution/templates/evolution/targets.html; then
      chk "Targets page renders" "$(T 60 docker exec babybuddy curl -s --max-time 30 -H "Host: $HOSTNAME_BB" -H 'Remote-User: akunito' -H 'X-Forwarded-Proto: https' "http://127.0.0.1:8000/children/$slug/evolution/targets/" | grep -c 'name="action" value="add"')" 1
    fi
    # Phase 5 API (AINF-578): Remote-User is ignored on /api/, so through nginx with the MCP account's token. The grant
    # (view_evolution, view_target, add_target for the two MCP accounts, nothing for the phones) is made BEFORE the deploy.
    if T 30 docker exec babybuddy test -f /app/www/public/evolution/api.py; then
      for n in claude-akunito claude-aga akunito-pixel aga-phone; do
        chk "evolution perms $n (required present, nothing beyond its role)" "$(sed -n "s/^EVP $n //p" <<<"$out")" ok
      done
      chk "API evolution without token" "$(curl "${R[@]}" "$B/api/children/$slug/evolution/")" 403
      chk "API targets without token" "$(curl "${R[@]}" "$B/api/targets/")" 403
      if [ -n "$token" ]; then
        # the token goes through curl's stdin config (never argv); a <(…) would be read once and empty afterwards
        tcurl() { printf 'header = "Authorization: Token %s"\n' "$token" | curl -K - "$@"; }
        code=$(umask 077; tcurl --max-time 30 --resolve "$HOSTNAME_BB:443:100.64.0.6" -s -o "$run/evo.json" -w '%{http_code}' "$B/api/children/$slug/evolution/")
        chk "API evolution with the MCP account" "$code" 200
        chk "API evolution has rows" "$(python3 -I -c 'import json,sys; print("yes" if json.load(open(sys.argv[1])).get("rows") else "no")' "$run/evo.json" 2>/dev/null)" yes
        rm -f "$run/evo.json"
        chk "API targets list with the MCP account" "$(tcurl --max-time 30 --resolve "$HOSTNAME_BB:443:100.64.0.6" -s -o /dev/null -w '%{http_code}' "$B/api/targets/")" 200
        chk "API empty target POST refused (add granted, nothing written)" "$(tcurl --max-time 30 --resolve "$HOSTNAME_BB:443:100.64.0.6" -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d '{}' "$B/api/targets/")" 400
      fi
    fi
  fi
  # Phase 6 (AINF-578): the two commands the host timers run must keep working in every later image: one JSON object
  # with ok=true and the shape babybuddy-notify parses (they only print, never send). Required whenever a host timer
  # that runs them exists, so an image without them fails the smoke instead of skipping the check.
  if T 30 docker exec babybuddy test -f /app/www/public/evolution/management/commands/evolution_digest.py \
     || systemctl cat babybuddy-digest.timer >/dev/null 2>&1 || systemctl cat babybuddy-feed-gap.timer >/dev/null 2>&1; then
    # (one `systemctl cat` per unit: with two names it exits 1 when either is missing, measured systemd 260, re-audit)
    local cmdout
    cmdout=$(T 120 docker exec -w /app/www/public -e DJANGO_SETTINGS_MODULE=babybuddy.settings.base babybuddy python3 manage.py evolution_digest --dry-run 2>/dev/null)
    chk "evolution_digest: JSON with date and messages" "$(python3 -I -c 'import json,sys; j=json.loads(sys.stdin.read().strip()); print("yes" if j.get("ok") is True and isinstance(j.get("date"), str) and isinstance(j.get("messages"), list) and all(isinstance(m.get("text"), str) and m["text"] for m in j["messages"]) else "no")' <<<"$cmdout" 2>/dev/null)" yes
    cmdout=$(T 120 docker exec -w /app/www/public -e DJANGO_SETTINGS_MODULE=babybuddy.settings.base babybuddy python3 manage.py evolution_feed_gap 2>/dev/null)
    chk "evolution_feed_gap: JSON with children" "$(python3 -I -c 'import json,sys; j=json.loads(sys.stdin.read().strip()); print("yes" if j.get("ok") is True and isinstance(j.get("children"), list) and all(isinstance(c, dict) and "due" in c for c in j["children"]) else "no")' <<<"$cmdout" 2>/dev/null)" yes
  fi
  # last, so a traceback caused by the requests above is seen too
  if logs=$(T 60 docker logs --since "$since" babybuddy 2>&1); then chk "tracebacks since start" "$(grep -c Traceback <<<"$logs")" 0
  else chk "docker logs readable" no yes; fi
  [ $fails -eq 0 ]
}
wait_up() { # $1 = seconds (a deadline: each probe can itself take up to 10 s)
  local start=$SECONDS code=""
  while [ $((SECONDS - start)) -lt "$1" ]; do
    code=$(T 10 docker exec babybuddy curl -s --max-time 5 -o /dev/null -w '%{http_code}' -H "Host: $HOSTNAME_BB" http://127.0.0.1:8000/api/ 2>/dev/null)
    [ "$code" = 403 ] && { say "up after $((SECONDS - start))s"; return 0; }
    sleep 3
  done
  say "not up after $1 s (last answer ${code:-none})"; return 1
}
rollback() {
  trap '' TERM HUP
  say "ROLLING BACK to $cur_ref"
  cp "$run/compose.before" "$COMPOSE"
  [ "$(sha256sum < "$COMPOSE")" = "$before_sum" ] || { say "PROD BROKEN: compose restore mismatch"; exit 3; }
  since=$(date -Is)
  (cd "$STACK" && T 300 docker compose up -d babybuddy) 2>&1 | sed 's/^/  compose: /'
  if wait_up 240 && smoke "$cur_id"; then
    if [ -n "$mig_upstream" ]; then
      say "PROD AT RISK: $cur_ref runs again (read-only smoke green) but on a schema migrated by $ver ($(tr '\n' ' ' <<<"$mig_upstream")): writes may fail. Restore $dump (pg_restore --clean into babybuddy, container stopped) and tell Diego. Marker $INFLIGHT left in place."
      exit 3
    fi
    rm -f "$INFLIGHT"
    say "ROLLED BACK: prod runs $cur_ref again, smoke green"; exit 1
  fi
  say "PROD BROKEN: rollback did not come up green — act now (dump: $dump; marker $INFLIGHT left in place)"; exit 3
}
on_signal() {
  say "signal received"
  $finished && exit 0
  $swapped && rollback
  exit 2
}
trap on_signal TERM HUP

# check: the smoke against what runs now, nothing changed (after a hand-applied config change, or any time — also with the
# in-flight marker present and during the Friday window, when a read-only look is most needed). Exit 0 green, 3 red.
if $checkonly; then
  nginx_hash=$(T 30 docker exec babybuddy sha256sum /config/nginx/site-confs/default.conf | cut -d' ' -f1)
  [ ${#nginx_hash} = 64 ] || die "could not read the inner nginx conf hash"
  since=$(T 30 docker inspect -f '{{.State.StartedAt}}' babybuddy)
  say "check of $cur_ref ($cur_id), running since $since"
  [ -e "$INFLIGHT" ] && say "WARNING: in-flight marker present ($(cat "$INFLIGHT")): an earlier deploy was killed after its swap"
  o=$(other_deploy) && say "WARNING: a dotfiles deploy runs now ($o): docker may restart under this check"
  if smoke "$cur_id"; then say "CHECK GREEN"; exit 0; fi
  say "CHECK RED"; exit 3
fi

# ---------- dump ----------
mkdir -p "$DUMPS"; chmod 700 "$DUMPS"
dump=$DUMPS/pre-$ver-$(date +%Y%m%dT%H%M%S).dump
PGPASSWORD=$(sed -n 's/^DB_PASSWORD=//p' "$STACK/.env") T 300 pg_dump -Fc -h 127.0.0.1 -p 5432 -U babybuddy -d babybuddy -f "$dump" || die "pg_dump failed"
[ "$(pg_restore -l "$dump" | grep -c 'TABLE DATA public core_feeding ')" = 1 ] || die "dump $dump lacks core_feeding data"
chmod 600 "$dump"; say "dump $dump ($(stat -c %s "$dump") bytes)"
ls -1t "$DUMPS"/pre-*.dump | tail -n +11 | xargs -r rm -f

# ---------- swap ----------
o=$(other_deploy) && die "a dotfiles deploy started meanwhile ($o)"
cp "$COMPOSE" "$run/compose.before"; before_sum=$(sha256sum < "$COMPOSE")
nginx_hash=$(T 30 docker exec babybuddy sha256sum /config/nginx/site-confs/default.conf | cut -d' ' -f1)
[ ${#nginx_hash} = 64 ] || die "could not read the inner nginx conf hash"
[ -n "$prev_name" ] && echo "$prev_name $(date -Is)" > "$STACK/.previous-image" || say "WARNING: what runs now has no local name; .previous-image not written"
swapped=true since=$(date -Is)   # before the marker: a TERM from here on rolls back (a rollback of an unchanged file is harmless)
echo "$run/compose.before" > "$INFLIGHT"
sed -i "s|^    image: .*\$|    image: $ref|" "$COMPOSE"
[ "$(diff "$run/compose.before" "$COMPOSE" | grep -c '^[<>]')" = 2 ] || { say "compose edit changed more than the image line"; rollback; }
say "compose up"
(cd "$STACK" && T 300 docker compose up -d babybuddy) 2>&1 | sed 's/^/  compose: /'
[ "$inject" = signal ] && { say "INJECTED: SIGTERM to myself"; kill -TERM $$; sleep 1; }
wait_up 240 || rollback
smoke "$want" || rollback
[ "$inject" = smoke ] && { say "INJECTED: smoke failure"; rollback; }
rm -f "$INFLIGHT"
finished=true
git -C "$HOME/.homelab" commit -q -m "AINF-578: babybuddy $ver ($want)" -- babybuddy/docker-compose.yml 2>&1 | grep -v '^warning: could not open' || true
say "DEPLOYED $ref, smoke green (dump $dump)"
exit 0
