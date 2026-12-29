#!/usr/bin/env bash
set -uo pipefail

SELF="${0##*/}"
note() { printf '%s: %s\n' "$SELF" "$*"; }
notify() {
    command -v notify-send >/dev/null 2>&1 || return 0
    notify-send -t "${1}" "Waybar" "${2}" >/dev/null 2>&1 || true
}

if [ -z "${XDG_RUNTIME_DIR:-}" ]; then
    XDG_RUNTIME_DIR="/run/user/$(id -u)"
    export XDG_RUNTIME_DIR
fi
if [ -z "${SWAYSOCK:-}" ]; then
    SWAYSOCK="$(ls -t "$XDG_RUNTIME_DIR"/sway-ipc.*.sock 2>/dev/null | head -1)"
    [ -n "$SWAYSOCK" ] && export SWAYSOCK
fi

MAIN_PID="$(systemctl --user show -p MainPID --value waybar.service 2>/dev/null || true)"
[ "${MAIN_PID:-0}" = "0" ] && MAIN_PID=""

mapfile -t ALL_PIDS < <(pgrep -x '\.?waybar(-wrapped)?' 2>/dev/null)

if [ -z "$MAIN_PID" ]; then
    if [ "${#ALL_PIDS[@]}" -eq 0 ]; then
        note "waybar is not running; starting the service instead of toggling"
        systemctl --user start waybar.service >/dev/null 2>&1 ||
            notify 5000 "not running, and the service failed to start"
        exit 0
    fi
    MAIN_PID="${ALL_PIDS[0]}"
    note "waybar is running outside systemd (pid $MAIN_PID); signalling it anyway"
fi

STRAYS=0
for pid in "${ALL_PIDS[@]}"; do
    [ "$pid" = "$MAIN_PID" ] && continue
    kill "$pid" 2>/dev/null && STRAYS=$((STRAYS + 1))
done
if [ "$STRAYS" -gt 0 ]; then
    note "killed $STRAYS stray waybar instance(s), kept pid $MAIN_PID"
    notify 4000 "Killed $STRAYS duplicate instance(s)"
fi

if command -v swaymsg >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    ACTIVE_OUTPUTS="$(swaymsg -t get_outputs 2>/dev/null |
        jq -r '[ .[] | select(.active) ] | length' 2>/dev/null || echo 1)"
    if [ "${ACTIVE_OUTPUTS:-1}" -gt 1 ]; then
        FOCUSED="$(swaymsg -t get_outputs 2>/dev/null |
            jq -r '.[] | select(.focused) | .name' 2>/dev/null | head -1)"
        UNPINNED="$(jq -r '
            if type == "array" then [ .[] | select(has("output") | not) ] | length
            else (if has("output") then 0 else 1 end) end' \
            "${XDG_CONFIG_HOME:-$HOME/.config}/waybar/config" 2>/dev/null || echo 0)"
        if [ "${UNPINNED:-0}" -gt 0 ]; then
            note "focused output is ${FOCUSED:-?}, but this waybar draws on all $ACTIVE_OUTPUTS — toggling every bar"
            notify 4000 "Toggling all $ACTIVE_OUTPUTS bars (Waybar hides per process, not per output)"
        fi
    fi
fi

kill -SIGUSR1 "$MAIN_PID" 2>/dev/null || {
    note "failed to signal waybar (pid $MAIN_PID)"
    notify 5000 "Toggle failed — could not signal pid $MAIN_PID"
    exit 1
}
exit 0
