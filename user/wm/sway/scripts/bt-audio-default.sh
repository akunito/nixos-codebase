#!/usr/bin/env bash
set -u
rt="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
STATE="$rt/bt-audio-default.state"
known_sink="" known_source="" prev_sink="" prev_source=""
# shellcheck disable=SC1090
[ -r "$STATE" ] && . "$STATE"

save() {
  printf 'known_sink=%q\nknown_source=%q\nprev_sink=%q\nprev_source=%q\n' "$known_sink" "$known_source" "$prev_sink" "$prev_source" \
    > "$STATE.tmp" && mv -f "$STATE.tmp" "$STATE"
}
configured() {
  timeout 2 pw-metadata 0 "default.configured.audio.$1" 2>/dev/null | sed -n 's/.*"name": *"\([^"]*\)".*/\1/p' | head -n1
}
is_bt() { case "$1" in bluez_*) return 0 ;; esac; return 1; }
set_default() {
  if timeout 3 pactl "set-default-$1" "$2" 2>/dev/null; then echo "bt-audio-default: default $1 -> $2"
  else echo "bt-audio-default: could not set the default $1 to $2"; fi
}
listed() {
  local out
  out="$(timeout 2 pactl list short "$1" 2>/dev/null)" || return 1
  [ -n "$out" ] || return 1
  awk '{ print $2 }' <<< "$out"
}
mac_of() {
  local n="$2"
  case "$1:$n" in
    sink:bluez_output.*) n="${n#bluez_output.}"; echo "${n%.*}" ;;
    source:bluez_input.*) [[ "$n" =~ ^bluez_input\.([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]] && { n="${n#bluez_input.}"; echo "${n//:/_}"; } ;;
  esac
}
lookup() {
  local e
  for e in $1; do [ "${e%%=*}" = "$2" ] && { echo "${e#*=}"; return 0; }; done
  return 1
}

follow() {
  local kind=$1 list=$2 cards=$3 now="" n m old cfg k p fb keep="" other=""
  while IFS= read -r n; do
    m="$(mac_of "$kind" "$n")"
    [ -n "$m" ] && now="$now $m=$n"
  done <<< "$list"
  k="known_$kind"; p="prev_$kind"
  cfg="$(configured "$kind")"
  for e in $now; do
    m="${e%%=*}"; n="${e#*=}"
    if old="$(lookup "${!k}" "$m")"; then
      if [ "$old" != "$n" ] && [ "$cfg" = "$old" ]; then set_default "$kind" "$n"; cfg="$n"; fi
    else
      if [ -n "$cfg" ] && ! is_bt "$cfg"; then printf -v "$p" '%s' "$cfg"; fi
      set_default "$kind" "$n"; cfg="$n"
    fi
  done
  for e in $now; do other="${e#*=}"; done
  for e in ${!k}; do
    m="${e%%=*}"; old="${e#*=}"
    lookup "$now" "$m" >/dev/null && continue
    if grep -qxF "bluez_card.$m" <<< "$cards"; then keep="$keep $e"; continue; fi
    if [ -z "$cfg" ]; then keep="$keep $e"; retry=1; continue; fi
    [ "$cfg" = "$old" ] || continue
    put_back "$kind" "$list" "$other"; cfg=""
  done
  printf -v "$k" '%s' "$(echo $now $keep)"
  if is_bt "$cfg" && ! grep -qxF "$cfg" <<< "$list"; then
    m="${cfg#bluez_output.}"; m="${m#bluez_input.}"; m="${m:0:17}"; m="${m//:/_}"
    grep -qxF "bluez_card.$m" <<< "$cards" || { echo "bt-audio-default: stale default $kind $cfg"; put_back "$kind" "$list" "$other"; }
  fi
  [ -n "${!k}" ] || printf -v "$p" '%s' ""
}

put_back() {
  local p="prev_$1" fb="BT_FALLBACK_${1^^}"
  if [ -n "$3" ]; then set_default "$1" "$3"
  elif [ -n "${!p}" ] && grep -qxF "${!p}" <<< "$2"; then set_default "$1" "${!p}"
  elif [ -n "${!fb:-}" ]; then set_default "$1" "${!fb}"
  else echo "bt-audio-default: nothing to put back as the default $1"; fi
}

WATCH_S=2000000 FAST_S=300000 HOT_S=10000000 OPEN_FLAT_S=1000000 BLIND_FLAT_S=6000000 FLOW_S=2000000 TX_RATE=15 KICK_MAX=3
watch_reset() { tx_last="" tx_at=0 flat_at=0 open_at=0 flow_at=0 kicks=0 ran="" next=$WATCH_S; }
watch_reset; blind=0
tx_packets() {
  timeout 2 hciconfig 2>/dev/null | awk '/TX bytes/ { for (i = 1; i <= NF; i++) if ($i ~ /^(acl|sco):/) { split($i, a, ":"); n += a[2]; ok = 1 } } END { if (ok) print n }'
}
transports_open() {
  local paths s m t
  paths="$(timeout 1 busctl --system tree org.bluez --list 2>/dev/null)" || return 1
  for s in $1; do
    m="$(mac_of sink "${s#*:}")"
    t="$(grep -E "/dev_$m/(.*/)?fd[0-9]+$" <<< "$paths" | tail -n1)"
    [ -n "$t" ] || return 1
    [ "$(timeout 1 busctl --system get-property org.bluez "$t" org.bluez.MediaTransport1 State 2>/dev/null)" = 's "active"' ] || return 1
  done
}
watch_silent() {
  local now t last=$tx_last at=$tx_at s running
  next=$WATCH_S
  now="$(tx_packets)"; t=${EPOCHREALTIME//[.,]/}; tx_last=$now tx_at=$t
  if [ -n "$now" ]; then blind=0
  elif [ $blind = 0 ]; then blind=1; echo "bt-audio-default: hciconfig gives no TX counters, a silent headset is not noticed"; fi
  [ -n "$now" ] && [ -n "$last" ] || { flat_at=0 open_at=0 flow_at=0; return 0; }
  if [ $(((now - last) * 1000000)) -ge $((TX_RATE * (t - at))) ]; then
    flat_at=0 open_at=0
    [ $flow_at != 0 ] || flow_at=$t
    [ $((t - flow_at)) -lt $FLOW_S ] || kicks=0
    return 0
  fi
  flow_at=0
  [ $kicks -lt $KICK_MAX ] || return 0
  running="$(timeout 2 pactl list short sinks 2>/dev/null | awk '$2 ~ /^bluez_output\./ && $NF == "RUNNING" { print $1 ":" $2 }')"
  [ "$running" = "$ran" ] || { ran=$running flat_at=0 open_at=0; }
  [ -n "$running" ] || return 0
  next=$FAST_S
  [ $flat_at != 0 ] || flat_at=$t
  if transports_open "$running"; then [ $open_at != 0 ] || open_at=$t; else open_at=0; fi
  if [ $open_at != 0 ]; then [ $((t - open_at)) -ge $OPEN_FLAT_S ] || return 0
  else [ $((t - flat_at)) -ge $BLIND_FLAT_S ] || return 0; fi
  kicks=$((kicks + 1)) flat_at=0 open_at=0 tx_last="" next=1000000
  for s in $running; do
    s=${s#*:}
    echo "bt-audio-default: $s runs but nothing is sent, restarting it ($kicks/$KICK_MAX)"
    timeout 3 pactl suspend-sink "$s" 1
    timeout 3 pactl suspend-sink "$s" 0
  done
}

retry=0 retries=0
reconcile() {
  local sinks sources cards
  retry=0
  sinks="$(listed sinks)" && sources="$(listed sources)" || { echo "bt-audio-default: pactl list failed or empty: nothing changed"; return 0; }
  cards="$(listed cards)" || cards=""
  follow sink "$sinks" "$cards"
  follow source "$sources" "$cards"
  save
  if [ $retry = 1 ] && [ $retries -lt 10 ]; then retries=$((retries + 1)); else retries=0; retry=0; fi
}

wait_server() {
  local d=1
  until timeout 2 pactl info >/dev/null 2>&1; do
    sleep "$d"
    d=$((d * 2)); [ "$d" -le "${BT_BACKOFF_MAX:-30}" ] || d="${BT_BACKOFF_MAX:-30}"
  done
}

while :; do
  wait_server
  reconcile
  pending=$retry due=$((${EPOCHREALTIME//[.,]/} + 1000000))
  exec 3< <(exec pactl subscribe 2>/dev/null)
  watch_reset; tick=0 hot=0 part=""
  while :; do
    to=3600
    if [ -n "$known_sink" ] || [ $hot -gt ${EPOCHREALTIME//[.,]/} ]; then
      left=$((tick - ${EPOCHREALTIME//[.,]/}))
      if [ $left -le 0 ]; then
        watch_silent
        left=${EPOCHREALTIME//[.,]/}
        [ $hot -le $left ] || [ $next -le $FAST_S ] || [ -z "$tx_last" ] || [ $kicks -ge $KICK_MAX ] || next=$FAST_S
        tick=$((left + next)) left=$next
      fi
      printf -v to '%d.%06d' $((left / 1000000)) $((left % 1000000))
    else watch_reset; tick=0; fi
    if [ $pending = 1 ]; then
      left=$((due - ${EPOCHREALTIME//[.,]/}))
      if [ $left -le 0 ]; then
        reconcile
        pending=$retry due=$((${EPOCHREALTIME//[.,]/} + 1000000))
        continue
      fi
      if [ $tick = 0 ] || [ $left -lt $((tick - ${EPOCHREALTIME//[.,]/})) ]; then
        printf -v to '%d.%06d' $((left / 1000000)) $((left % 1000000))
      fi
    fi
    if IFS= read -r -t "$to" line <&3; then
      line=$part$line part=""
      case "$line" in *"'new' on sink #"*) hot=$((${EPOCHREALTIME//[.,]/} + HOT_S)); [ -n "$known_sink" ] || kicks=0; [ $kicks != 0 ] || tick=1 ;; esac
      case "$line" in
        *"'new' on card #"* | *"'remove' on card #"* | *"'new' on sink #"* | *"'remove' on sink #"* | \
        *"'new' on source #"* | *"'remove' on source #"*) pending=1; due=$((${EPOCHREALTIME//[.,]/} + 1000000)) ;;
      esac
    else
      [ $? -gt 128 ] || break
      part=$part$line
    fi
  done
  exec 3<&-
  echo "bt-audio-default: pactl subscribe ended, waiting for the server"
  sleep 1
done
