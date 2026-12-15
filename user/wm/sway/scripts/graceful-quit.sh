#!/usr/bin/env bash
# Quit the browsers with their own Quit shortcut before logout/reboot/poweroff, SIGKILL whatever is
# still alive after the grace period. Called by rofi-power-mode.sh (under `timeout 30`) and the swaynag exit button (swayfx-config.nix).
# Measured 2026-10-29 (DESK, Zen 1.22.1b):
#  - at poweroff/reboot sddm-helper gets SIGTERM and sway dies FIRST; Zen loses its display and dies
#    without a clean shutdown (sessionCheckpoints.json never gets profile-before-change). Last clean
#    Zen exit before this script: 2026-10-23.
#  - SIGTERM to the Zen main process is no better: instant exit, same missing checkpoints.
#  - consequence seen 2026-10-25: an add-on shadowed by an about:debugging temporary copy stayed
#    hidden+disabled (cleanupTemporaryAddons runs only on clean shutdown); session restore is also at risk.
# Ctrl+Q = key_quitApplication on Linux (zen-keyboard-shortcuts.json: accel+q; Ctrl+Shift+Q does
# nothing, measured): the File > Quit path, saves every window. Diego's profile has
# browser.warnOnQuitShortcut=false, so no dialog; a beforeunload prompt just runs into the timeout.
# Keys go through the seat, so rofi (exclusive keyboard grab) must be gone first: callers run this detached.
set -uo pipefail
PATH="$HOME/.nix-profile/bin:/run/current-system/sw/bin:/etc/profiles/per-user/${USER:-$(id -un)}/bin:$PATH"

GRACE="${GRACEFUL_QUIT_TIMEOUT:-7}"
[[ "$GRACE" =~ ^[0-9]+$ ]] || GRACE=7
# A browser with no window left is already quitting (Firefox unmaps at quit-application): give it up to
# HARD s before SIGKILL. 2026-11-16 reboot: Zen had no window at the 3.5 s retry and was still alive at 7 s
# -> SIGKILL, the unclean exit this script exists to prevent (AINF-555; slow exit, cause not measured).
HARD="${GRACEFUL_QUIT_HARD_TIMEOUT:-20}"
GRACE=$((10#$GRACE))   # "08" would be octal in $(( ))
[[ "$HARD" =~ ^[0-9]+$ ]] && HARD=$((10#$HARD)) && [ "$HARD" -ge "$GRACE" ] || HARD=$GRACE
APP_RE="${GRACEFUL_QUIT_APP_RE:-^zen(-beta|-twilight)?$}"   # sway app_id regex (zen, zen-beta, zen-twilight)

# A zombie (exited, parent not reaped yet) counts as gone; kill -0 succeeds on it.
running() { local st; st=$(cat "/proc/$1/stat" 2>/dev/null) || return 1; st="${st##*) }"; [ "${st%% *}" != Z ]; }
log() { logger -t graceful-quit -- "$*" 2>/dev/null || true; }

# rofi still holds the keyboard for a moment after the menu closes; keys sent then are lost.
for _ in $(seq 1 20); do pgrep -x rofi >/dev/null || break; sleep 0.1; done

# "pid con_id" per browser process, one window each (one Quit per process); tiled first, so a
# floating Picture-in-Picture window is not the one that gets the keys.
windows() {
  swaymsg -t get_tree 2>/dev/null | jq -r --arg re "$APP_RE" --arg pid "${1:-}" '
    [recurse(.nodes[]?, .floating_nodes[]?) | select(.pid != null and ((.app_id // "") | test($re)))
     | select($pid == "" or (.pid | tostring) == $pid)]
    | sort_by(.type == "floating_con") | unique_by(.pid) | .[] | "\(.pid) \(.id)"'
}
mapfile -t targets < <(windows)
[ "${#targets[@]}" -gt 0 ] || exit 0

# -s 200: a fresh virtual keyboard uploads its keymap first; without the pause Zen dropped the
# chord in 4 of 5 nested-sway runs (measured 2026-10-29), with it 8 of 8 quit cleanly.
send_quit() {
  swaymsg "[con_id=$2] focus" >/dev/null 2>&1 || { log "con $2 gone, no quit sent to pid $1"; return 1; }
  sleep 0.15   # focus + scratchpad show/fullscreen lift settle before the check below
  [ "$(swaymsg -t get_tree 2>/dev/null | jq '[recurse(.nodes[]?, .floating_nodes[]?) | select(.focused)][0].id')" = "$2" ] \
    || { log "con $2 not focused, no quit sent to pid $1"; return 1; }
  wtype -s 200 -M ctrl -d 30 -k q -m ctrl 2>/dev/null || log "wtype failed for pid $1"
  log "quit sent to pid $1 (con $2)"
}

pids=() sent=0
for t in "${targets[@]}"; do
  pids+=("${t% *}")
  send_quit "${t% *}" "${t#* }" && sent=1
done
# Nothing typed (wtype missing, focus refused): waiting would only delay the session action.
[ "$sent" -eq 1 ] || GRACE=0

start=$(date +%s%N)
limit=$GRACE
deadline=$(( start + limit * 1000000000 ))
retry_at=$(( start + GRACE * 500000000 ))
retried=0
# One clock read per pass: reading it twice let retry_at fall between the reads and skip the retry.
while now=$(date +%s%N); [ "$now" -lt "$deadline" ]; do
  do_retry=0; [ "$retried" -eq 0 ] && [ "$now" -ge "$retry_at" ] && do_retry=1
  alive=0
  for pid in "${pids[@]}"; do
    running "$pid" || continue
    alive=1
    # From the retry point on, every pass: Firefox unmaps its windows at quit-application, so a window
    # means retry the chord once (fresh con_id, a stale one would type into whatever has focus), and
    # no window means already quitting -> extend to HARD once (also when the retried chord did it).
    if [ "$now" -ge "$retry_at" ]; then
      w=$(windows "$pid" | head -n1)
      if [ -n "$w" ]; then
        [ "$do_retry" -eq 1 ] && send_quit "$pid" "${w#* }"
      elif [ "$limit" -lt "$HARD" ]; then
        limit=$HARD
        deadline=$(( start + limit * 1000000000 ))
        log "pid $pid has no window left (quitting), waiting up to ${HARD}s"
      fi
    fi
  done
  [ "$alive" -eq 0 ] && { log "all quit cleanly in $(( ($(date +%s%N) - start) / 1000000 )) ms"; exit 0; }
  [ "$do_retry" -eq 1 ] && retried=1
  sleep 0.2
done

for pid in "${pids[@]}"; do
  running "$pid" || continue
  log "pid $pid still alive after ${limit}s, SIGKILL"
  kill -KILL "$pid" 2>/dev/null || true
done
exit 0
