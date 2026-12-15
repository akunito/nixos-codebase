#!/usr/bin/env bash
# Show the login QR of a per-phone Baby Buddy account (AINF-567) for the official Android app's "QR code" login.
# The phones never get a superuser token: accounts akunito-pixel / aga-phone (34 core perms, no child edits, no
# password). The token goes ssh -> payload -> PNG in /dev/shm -> image viewer, never to stdout or a terminal
# scrollback, and the PNG is deleted when the viewer closes.
# usage: scripts/babybuddy/device-qr.sh akunito-pixel|aga-phone [--rotate]   (--rotate = new token, old one dies)
set -euo pipefail
user=${1:?usage: device-qr.sh <akunito-pixel|aga-phone> [--rotate]}
case $user in akunito-pixel|aga-phone) ;; *) echo "unknown device account: $user" >&2; exit 2 ;; esac
rotate=False; [ "${2:-}" = --rotate ] && rotate=True
umask 077
png=$(mktemp -p /dev/shm bbqr.XXXXXX.png); trap 'rm -f "$png"' EXIT
ssh -p 56777 akunito@100.64.0.6 "docker exec -w /app/www/public -e DJANGO_SETTINGS_MODULE=babybuddy.settings.base babybuddy python3 manage.py shell -c '
import json
from django.contrib.auth import get_user_model
u = get_user_model().objects.get(username=\"$user\", is_superuser=False)
k = u.settings.api_key(reset=$rotate).key
print(\"BABYBUDDY-LOGIN:\" + json.dumps({\"url\": \"https://babybuddy.local.akunito.com/\", \"api_key\": k, \"session_cookies\": {}}))'" 2>/dev/null \
  | grep '^BABYBUDDY-LOGIN:' | nix shell nixpkgs#qrencode -c qrencode -s 10 -m 4 -o "$png"
[ -s "$png" ] || { echo "no QR produced (ssh/docker/user?)" >&2; exit 1; }
echo "Scan it in the app: Login -> QR code. Check the app shows https://babybuddy.local.akunito.com/ before pressing login. Close the image window when done."
swayimg "$png" 2>/dev/null || feh "$png"
