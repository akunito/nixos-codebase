#!/usr/bin/env bash
# qa-api-key.sh mint <qa-user> | revoke — DEV ONLY (see qa_api_key.py). Prints "KEY <token>" or "OK revoked N".
source "$(dirname "$0")/common.sh"
running "$DEV_AIO" || die "$DEV_AIO is not running"
assert_dev_targets_dev_db
env_file=$(mkenv)
printf 'PT_ACTION=%s\nPT_USER=%s\n' "${1:?mint|revoke}" "${2:-}" >"$env_file"
docker exec -i --env-file "$env_file" -w /app/backend "$DEV_AIO" python manage.py shell <"$here/qa_api_key.py" 2>&1 \
  | grep -E '^(KEY|OK|FATAL|Traceback|[A-Za-z_.]+(Error|DoesNotExist))' || true
