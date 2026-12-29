#!/usr/bin/env bash

set -euo pipefail

LOCK_FILE="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/swaylock-with-grace.lock"
exec 200>"$LOCK_FILE" || exec sway-lock
if ! flock -n 200; then
  exit 0
fi
if sway-lock held; then
  exit 0
fi

GRACE_PERIOD=4

note=$(timeout 2 notify-send -p -u normal -t 5000 "Screen Locking" "Locking in ${GRACE_PERIOD} seconds... (move mouse to cancel)" -h string:x-canonical-private-synchronous:screenlock) || true

CANCEL_FLAG=$(mktemp "${LOCK_FILE%/*}/swaylock-grace.XXXXXX") || exec sway-lock 200>&-
rm -f "$CANCEL_FLAG"

swayidle -w timeout 1 "true" resume "touch ${CANCEL_FLAG}" 200>&- &
IDLE_PID=$!

ELAPSED=0
while (( $(echo "$ELAPSED < $GRACE_PERIOD" | bc -l) )); do
  sleep 0.5
  ELAPSED=$(echo "$ELAPSED + 0.5" | bc -l)

  if [ -f "$CANCEL_FLAG" ]; then
    timeout 2 notify-send -u normal -t 2000 "Lock Cancelled" "User activity detected" -h string:x-canonical-private-synchronous:screenlock || true
    kill "$IDLE_PID" 2>/dev/null || true
    wait "$IDLE_PID" 2>/dev/null || true
    rm -f "$CANCEL_FLAG"
    exit 0
  fi
done

kill -KILL "$IDLE_PID" 2>/dev/null || true
wait "$IDLE_PID" 2>/dev/null || true
rm -f "$CANCEL_FLAG"

timeout 1 swaymsg 'output * power on' 2>/dev/null || true
sleep 0.2

timeout 1 busctl --user --auto-start=no call org.freedesktop.Notifications /org/freedesktop/Notifications org.freedesktop.Notifications CloseNotification u "${note:-0}" >/dev/null 2>&1 || true

exec sway-lock 200>&-
