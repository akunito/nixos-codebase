#!/usr/bin/env bash
set -uo pipefail
PATH="$HOME/.nix-profile/bin:/run/current-system/sw/bin:/etc/profiles/per-user/${USER:-$(id -un)}/bin:$PATH"

GRACE="${GRACEFUL_QUIT_TIMEOUT:-7}"
[[ "$GRACE" =~ ^[0-9]+$ ]] || GRACE=7
HARD="${GRACEFUL_QUIT_HARD_TIMEOUT:-20}"
GRACE=$((10#$GRACE))
[[ "$HARD" =~ ^[0-9]+$ ]] && HARD=$((10#$HARD)) && [ "$HARD" -ge "$GRACE" ] || HARD=$GRACE
APP_RE="${GRACEFUL_QUIT_APP_RE:-^zen(-beta|-twilight)?$}"

running() { local st; st=$(cat "/proc/$1/stat" 2>/dev/null) || return 1; st="${st##*) }"; [ "${st%% *}" != Z ]; }
log() { logger -t graceful-quit -- "$*" 2>/dev/null || true; }

for _ in $(seq 1 20); do pgrep -x rofi >/dev/null || break; sleep 0.1; done

windows() {
  swaymsg -t get_tree 2>/dev/null | jq -r --arg re "$APP_RE" --arg pid "${1:-}" '
    [recurse(.nodes[]?, .floating_nodes[]?) | select(.pid != null and ((.app_id // "") | test($re)))
     | select($pid == "" or (.pid | tostring) == $pid)]
    | sort_by(.type == "floating_con") | unique_by(.pid) | .[] | "\(.pid) \(.id)"'
}
mapfile -t targets < <(windows)
[ "${#targets[@]}" -gt 0 ] || exit 0

send_quit() {
  swaymsg "[con_id=$2] focus" >/dev/null 2>&1 || { log "con $2 gone, no quit sent to pid $1"; return 1; }
  sleep 0.15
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
[ "$sent" -eq 1 ] || GRACE=0

start=$(date +%s%N)
limit=$GRACE
deadline=$(( start + limit * 1000000000 ))
retry_at=$(( start + GRACE * 500000000 ))
retried=0
while now=$(date +%s%N); [ "$now" -lt "$deadline" ]; do
  do_retry=0; [ "$retried" -eq 0 ] && [ "$now" -ge "$retry_at" ] && do_retry=1
  alive=0
  for pid in "${pids[@]}"; do
    running "$pid" || continue
    alive=1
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
