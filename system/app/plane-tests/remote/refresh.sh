#!/usr/bin/env bash
# plane-dev-refresh (APLANE-8): copy prod Plane into dev, sanitize, verify.
#
#   1. preflight (incl. dev's sign-in provider is configured, L3-06's condition) + backup of the
#      current dev database + keep the encrypted settings dev can decrypt (APLANE-69), put back over
#      prod's after step 4
#   2. stop the dev app, recreate the dev database
#   3. pg_dump prod (without the data of api_activity_logs, webhook_logs, sessions) → dev
#   4. sanitize part 1 (SQL, app still stopped): webhooks, API tokens, email → mailpit, password login
#   5. flush dev redis + purge the dev celery queue
#   6. mirror uploads prod → dev
#   7. recreate + start the dev app, sanitize part 2 (drop friend + leftyspace workspaces)
#   8. L3-00 dev safety test — the refresh fails if it fails
#   9. QA seed (qa + qa-2) + seed contract check
#  10. dev sign-in still configured (dev's own encrypted settings were kept across the copy, APLANE-69)
#
# Prod is only ever read: pg_dump runs in a read-only transaction, mc only reads the prod bucket.
source "$(dirname "$0")/common.sh"

start=$(date +%s)
dev_env=$DEV_DIR/.env
prod_env=$PROD_DIR/.env

# ---- 1. preflight -----------------------------------------------------------
for c in "$DEV_DB" "$DEV_REDIS" "$DEV_MQ" "$DEV_MAILPIT" plane-dev-minio plane-minio plane-aio; do
  running "$c" || die "$c is not running (mailpit missing? run: run.sh setup-dev)"
done
assert_dev_targets_dev_db
grep -q 'EMAIL_HOST: plane-dev-mailpit' "$DEV_DIR/docker-compose.yml" \
  || die "dev compose still sends mail to the real relay — run: run.sh setup-dev"

backup_dir=$HOME/backups/plane-dev
mkdir -p "$backup_dir"
backup=$backup_dir/plane-dev-$(date +%Y%m%d-%H%M%S).dump
log "backup of the current dev database → $backup"
docker exec "$DEV_DB" pg_dump -Fc -U "$(envval "$dev_env" POSTGRES_USER)" -d "$(envval "$dev_env" POSTGRES_DB)" >"$backup"
ls -1t "$backup_dir"/plane-dev-*.dump | tail -n +4 | xargs -r rm -f   # keep 3

# APLANE-69: dev's SECRET_KEY has differed from prod's since APLANE-27, and every is_encrypted
# instance_configurations row is Fernet over a key derived from SECRET_KEY. The prod copy below
# therefore brings rows dev cannot decrypt; decrypt_data swallows the error and returns "", so the
# Pocket ID secret silently reads as unset and L3-06 goes red at the next deploy (measured
# 2026-11-19: /auth/gitea/ → error_code=5112 GITEA_NOT_CONFIGURED). Keep dev's own ciphertext and
# put it back after the copy. Only ciphertext moves; no key is ever read.
# The probe is L3-06's exact condition (l3_config.sh). It runs BEFORE anything is destroyed too:
# saving the ciphertext of a dev that already cannot sign in (an earlier refresh, a rotated key)
# would carry the breakage over and only show at step 10, with dev's database already replaced.
dev_base=https://plane-dev.local.akunito.com
signin_ok() {
  local loc cb
  loc=$(curl -sS -m 20 -o /dev/null -w '%{redirect_url}' "$dev_base/auth/gitea/" || true)
  cb=$(python3 -c "import sys,urllib.parse as u; q=u.parse_qs(u.urlparse(sys.argv[1]).query); print(q.get('redirect_uri',[''])[0], bool(q.get('client_id')))" "$loc")
  signin_detail="/auth/gitea/ → ${loc%%&*}"
  [[ "$loc" == https://auth.akunito.com/authorize\?* ]] && [ "$cb" = "$dev_base/auth/gitea/callback/ True" ]
}
# PT_REFRESH_SKIP_SIGNIN_CHECK=1 is the way out when dev's app is down or dev is broken for another
# reason and a refresh is the repair: dev's rows are then saved unverified, and step 10 still checks.
dev_encrypted=$(mkenv)
if [ "${PT_REFRESH_SKIP_SIGNIN_CHECK:-0}" = 1 ]; then
  log "WARN: PT_REFRESH_SKIP_SIGNIN_CHECK=1 — dev's encrypted settings are saved without checking them"
  dev_psql -c "COPY (SELECT key, value FROM instance_configurations WHERE is_encrypted AND coalesce(value, '') <> '' ORDER BY key) TO STDOUT" >"$dev_encrypted"
else
  running "$DEV_AIO" || die "$DEV_AIO is not running, so dev's encrypted settings cannot be checked before they are kept. Start it, or rerun with PT_REFRESH_SKIP_SIGNIN_CHECK=1"
  signin_ok || die "dev sign-in is already broken before the refresh ($signin_detail); keeping its encrypted settings would carry that over. Restore GITEA_CLIENT_SECRET first (APLANE-69 has the recipe), or rerun with PT_REFRESH_SKIP_SIGNIN_CHECK=1"
  # Only rows dev's own app can decrypt count as dev's: one that cannot is a leftover prod ciphertext
  # from an older refresh, and is emptied below like any other. Dev's app decrypts with its own key and
  # prints key names only.
  readable=$(docker exec -i -w /app/backend "$DEV_AIO" python manage.py shell <<'PY' | sed -n 's/^READABLE //p'
from plane.license.models import InstanceConfiguration
from plane.license.utils.encryption import decrypt_data
for c in InstanceConfiguration.objects.filter(is_encrypted=True).exclude(value__isnull=True).exclude(value="").order_by("key"):
    if decrypt_data(c.value):
        print("READABLE", c.key)
PY
)
  [ -n "$readable" ] || die "dev's app can decrypt none of its encrypted settings, although sign-in works — refusing to guess"
  keys=$(printf "'%s'," $readable); keys=${keys%,}
  dev_psql -c "COPY (SELECT key, value FROM instance_configurations WHERE is_encrypted AND key IN ($keys) ORDER BY key) TO STDOUT" >"$dev_encrypted"
fi
log "kept dev's encrypted settings: $(cut -f1 "$dev_encrypted" | paste -sd' ' -)"

on_fail() {
  local rc=$?
  [ "$rc" -eq 0 ] && return
  printf '\n[refresh] FAILED (exit %s). Dev may be half-restored. Restore the previous dev DB with:\n' "$rc" >&2
  printf '  docker stop %s && docker exec -i %s pg_restore --clean --if-exists --no-owner -U <user> -d <db> < %s && docker start %s\n' \
    "$DEV_AIO" "$DEV_DB" "$backup" "$DEV_AIO" >&2
}
trap 'on_fail; rm -rf "$PT_TMP"' EXIT

# ---- 2. stop the app, recreate the database ---------------------------------
log "stopping $DEV_AIO"
docker stop "$DEV_AIO" >/dev/null

dev_user=$(envval "$dev_env" POSTGRES_USER)
dev_dbname=$(envval "$dev_env" POSTGRES_DB)
log "recreating dev database '$dev_dbname' (inside $DEV_DB)"
docker exec "$DEV_DB" psql -v ON_ERROR_STOP=1 -q -U "$dev_user" -d postgres \
  -c "DROP DATABASE IF EXISTS \"$dev_dbname\" WITH (FORCE);"
docker exec "$DEV_DB" psql -v ON_ERROR_STOP=1 -q -U "$dev_user" -d postgres \
  -c "CREATE DATABASE \"$dev_dbname\" OWNER \"$dev_user\";"

# ---- 3. dump prod → restore dev ---------------------------------------------
log "copying prod → dev (log tables schema-only)"
penv=$(prod_env_file)
docker exec -i --env-file "$penv" -e PGOPTIONS='-c default_transaction_read_only=on' "$DEV_DB" \
  pg_dump --no-owner --no-privileges \
    --exclude-table-data=api_activity_logs \
    --exclude-table-data=webhook_logs \
    --exclude-table-data=sessions \
  | docker exec -i "$DEV_DB" psql -v ON_ERROR_STOP=1 -q -U "$dev_user" -d "$dev_dbname" >/dev/null

# ---- 4. sanitize part 1 -----------------------------------------------------
log "sanitize part 1 (webhooks, api tokens, sessions, email, password login)"
dev_psql <"$here/sanitize.sql"

log "restoring dev's own encrypted settings over prod's"
# A prod row with no dev counterpart would stay prod's ciphertext: unreadable here (dev reads it as
# "" and logs an exception on every read) and protected only by the keys staying different. It is
# emptied instead, which is what dev read anyway, and named.
blanked=$({ printf 'CREATE TEMP TABLE keep_enc (key text PRIMARY KEY, value text NOT NULL);\nCOPY keep_enc FROM STDIN;\n'
  cat "$dev_encrypted"; printf '\\.\n'
  printf 'UPDATE instance_configurations c SET value = k.value FROM keep_enc k WHERE c.key = k.key AND c.is_encrypted;\n'
  printf "UPDATE instance_configurations SET value = '' WHERE is_encrypted AND coalesce(value, '') <> '' AND key NOT IN (SELECT key FROM keep_enc) RETURNING key;\n"
} | dev_psql -At | sort | paste -sd' ' -)
[ -z "$blanked" ] || log "  encrypted settings emptied on dev (no readable dev value kept for them): $blanked"

# ---- 5. caches and queues ---------------------------------------------------
log "flushing dev redis + purging the dev celery queue"
docker exec "$DEV_REDIS" redis-cli FLUSHALL >/dev/null
docker exec "$DEV_MQ" rabbitmqctl purge_queue -p "$(envval "$dev_env" RABBITMQ_VHOST)" celery >/dev/null

# ---- 6. uploads -------------------------------------------------------------
log "mirroring uploads prod → dev"
menv=$(mkenv)
{
  echo "MC_HOST_prod=http://$(envval "$prod_env" AWS_ACCESS_KEY_ID):$(envval "$prod_env" AWS_SECRET_ACCESS_KEY)@plane-minio:9000"
  echo "MC_HOST_dev=http://$(envval "$dev_env" AWS_ACCESS_KEY_ID):$(envval "$dev_env" AWS_SECRET_ACCESS_KEY)@plane-dev-minio:9000"
} >"$menv"
prod_bucket=$(envval "$prod_env" AWS_S3_BUCKET_NAME)
dev_bucket=$(envval "$dev_env" AWS_S3_BUCKET_NAME)
mc_name=plane-tests-mc-$$
# AINF-475: minio/mc is gone from Docker Hub (404); pgsty/mc is the maintained fork of the client.
docker create --name "$mc_name" --env-file "$menv" --network plane_default \
  pgsty/mc:RELEASE.2026-10-18T00-00-00Z@sha256:6ecdaec70bc5e8cf9d0e9a70c190f3beb1c83f11617ff4333f1fcd71ab1daf18 mirror --quiet --overwrite --remove "prod/$prod_bucket" "dev/$dev_bucket" >/dev/null
docker network connect plane-dev_default "$mc_name"
if ! docker start -a "$mc_name" >/dev/null; then
  docker rm -f "$mc_name" >/dev/null
  die "uploads mirror failed"
fi
docker rm -f "$mc_name" >/dev/null

# ---- 7. start the app, sanitize part 2 --------------------------------------
log "recreating + starting $DEV_AIO"
(cd "$DEV_DIR" && docker compose up -d "$DEV_AIO" >/dev/null)
assert_dev_targets_dev_db
wait_healthy "$DEV_AIO" 420

log "sanitize part 2 (drop workspaces: $DEV_DROP_WORKSPACES)"
docker exec -i -e PT_DROP_WORKSPACES="$DEV_DROP_WORKSPACES" -w /app/backend "$DEV_AIO" \
  python manage.py shell <"$here/delete_workspaces.py" 2>&1 | { grep -v 'objects imported' || true; }
docker exec "$DEV_REDIS" redis-cli FLUSHALL >/dev/null

# ---- 8. safety test ---------------------------------------------------------
log "running L3-00 dev safety"
bash "$here/l3_00_dev_safety.sh"

# ---- 9. QA seed (the prod copy has no qa workspaces) ------------------------
bash "$here/seed-qa.sh"

# ---- 10. sign-in still configured (APLANE-69) --------------------------------
# Without this, a refresh that leaves sign-in unconfigured makes every following deploy fail L3-06
# and restore, far from the cause.
signin_ok || die "dev sign-in is broken after the refresh ($signin_detail) although it worked before it"
log "dev sign-in configured, L3-06's condition holds"

log "refresh done in $(( $(date +%s) - start ))s"
