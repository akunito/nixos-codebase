#!/usr/bin/env bash
# bt-audio-default (Diego 2026-12-07): a Bluetooth headset that connects becomes DESK's default sink AND default source (its
# WirePlumber headset loopback `bluez_input.<MAC>`, so WirePlumber's autoswitch goes to HFP only while something captures);
# when it disconnects, the defaults go back to what they were before it connected.
# Not WirePlumber-native (read in 0.5.14 default-nodes/*.lua): the configured default gets +30000 over priority.session and
# the stored history +20001-i, so a priority rule would have to exceed 30000 + the Sound Blaster's priority, and would then
# also beat any default Diego picks while the headset is connected, and nothing in WirePlumber restores the previous one.
# Headsets are identified by MAC (bluez_card.<MAC_>, sink bluez_output.<MAC_>.N, source bluez_input.<MAC with colons>; the SCO
# node bluez_input.<MAC_>.0 behind the loopback exists only in HFP and is never the default). Only a MAC appearing or going
# is acted on, never re-asserted: a default Diego picks by hand while it is connected stays (audit F2). A profile switch
# renames the sink (A2DP .1 <-> HFP .0): the default follows the rename only if it named the old node.
# A MAC appearing: its nodes become the defaults; the previous default is remembered only when it is not a Bluetooth node.
# A MAC going while its bluez_card is no longer listed: a configured default that still names it is replaced by another
# headset's, else the remembered one, else BT_FALLBACK_SINK/SOURCE (after a login the remembered one is unknown), so no stale
# configured default is left. Its card still listed = a profile switch in progress: nothing is done (audit F3). A failed
# `pactl list`, or an empty one (a server just started), changes nothing (audit F3).
# An empty configured-default read (WirePlumber not done restoring its metadata after a restart) is "unknown": the gone
# headset stays known and the reconcile runs again 1 s later, 10 times at most. Independently of what this script remembers,
# a configured default naming a bluez_* node that is not listed and whose card is not listed is stale and is replaced
# (remembered default if listed, else the fallback): a restart or login with a persisted headset default never leaves the
# effective default to WirePlumber's priority guess (live 2026-12-07: it fell to the C920 webcam).
# First start with a headset already connected (a login): it is switched to; the state in $XDG_RUNTIME_DIR keeps a restart
# of this unit from switching again (audit F4).
# Events: `pactl subscribe`, only 'new'/'remove' on card/sink/source (on DESK, measured by the audit: 141 of 145 events in
# 20 s were client events from pollers), debounced 1 s from the last relevant one. The server going away (pipewire-pulse restart) is waited for here
# with a bounded backoff, not by exiting (audit F5).
# Env: BT_FALLBACK_SINK, BT_FALLBACK_SOURCE (node names, may be empty); BT_BACKOFF_MAX (s, default 30; tests).
set -u
rt="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
STATE="$rt/bt-audio-default.state"
known_sink="" known_source="" prev_sink="" prev_source=""   # known_* = "MAC_=node ..." pairs
# shellcheck disable=SC1090
[ -r "$STATE" ] && . "$STATE"

save() {
  printf 'known_sink=%q\nknown_source=%q\nprev_sink=%q\nprev_source=%q\n' "$known_sink" "$known_source" "$prev_sink" "$prev_source" \
    > "$STATE.tmp" && mv -f "$STATE.tmp" "$STATE"
}
configured() {  # $1 sink|source -> the configured default's node name (WirePlumber metadata), or nothing
  timeout 2 pw-metadata 0 "default.configured.audio.$1" 2>/dev/null | sed -n 's/.*"name": *"\([^"]*\)".*/\1/p' | head -n1
}
is_bt() { case "$1" in bluez_*) return 0 ;; esac; return 1; }
set_default() {  # $1 sink|source, $2 node
  if timeout 3 pactl "set-default-$1" "$2" 2>/dev/null; then echo "bt-audio-default: default $1 -> $2"
  else echo "bt-audio-default: could not set the default $1 to $2"; fi
}
listed() {  # $1 sinks|sources|cards -> node names on stdout; fails when pactl fails or lists nothing
  local out
  out="$(timeout 2 pactl list short "$1" 2>/dev/null)" || return 1
  [ -n "$out" ] || return 1
  awk '{ print $2 }' <<< "$out"
}
mac_of() {  # $1 kind, $2 node -> MAC_ of a headset node, or nothing
  local n="$2"
  case "$1:$n" in
    sink:bluez_output.*) n="${n#bluez_output.}"; echo "${n%.*}" ;;
    source:bluez_input.*) [[ "$n" =~ ^bluez_input\.([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]] && { n="${n#bluez_input.}"; echo "${n//:/_}"; } ;;
  esac
}
lookup() {  # $1 "MAC_=node ..." list, $2 MAC_ -> node
  local e
  for e in $1; do [ "${e%%=*}" = "$2" ] && { echo "${e#*=}"; return 0; }; done
  return 1
}

follow() {  # $1 sink|source, $2 its node list, $3 the card list
  local kind=$1 list=$2 cards=$3 now="" n m old cfg k p fb keep="" other=""
  while IFS= read -r n; do
    m="$(mac_of "$kind" "$n")"
    [ -n "$m" ] && now="$now $m=$n"
  done <<< "$list"
  k="known_$kind"; p="prev_$kind"
  cfg="$(configured "$kind")"
  for e in $now; do   # appeared, or renamed
    m="${e%%=*}"; n="${e#*=}"
    if old="$(lookup "${!k}" "$m")"; then
      if [ "$old" != "$n" ] && [ "$cfg" = "$old" ]; then set_default "$kind" "$n"; cfg="$n"; fi
    else
      if [ -n "$cfg" ] && ! is_bt "$cfg"; then printf -v "$p" '%s' "$cfg"; fi  # unknown (empty) never overwrites it
      set_default "$kind" "$n"; cfg="$n"
    fi
  done
  for e in $now; do other="${e#*=}"; done
  for e in ${!k}; do  # gone
    m="${e%%=*}"; old="${e#*=}"
    lookup "$now" "$m" >/dev/null && continue
    if grep -qxF "bluez_card.$m" <<< "$cards"; then keep="$keep $e"; continue; fi  # profile switch in progress
    # Unknown is not "different" (live 2026-12-07: after a PipeWire restart WirePlumber had not restored its metadata
    # yet, the entry was dropped, then the persisted headset default came back stale): keep it and look again soon.
    if [ -z "$cfg" ]; then keep="$keep $e"; retry=1; continue; fi
    [ "$cfg" = "$old" ] || continue  # Diego picked something else meanwhile: his choice stays
    put_back "$kind" "$list" "$other"; cfg=""
  done
  printf -v "$k" '%s' "$(echo $now $keep)"
  # Whatever this script remembers: a configured default that names a headset node which is not listed and whose card
  # is not listed either (a restart, a login with a persisted headset default) is stale and replaced. A non-Bluetooth
  # default is never touched here.
  if is_bt "$cfg" && ! grep -qxF "$cfg" <<< "$list"; then
    m="${cfg#bluez_output.}"; m="${m#bluez_input.}"; m="${m:0:17}"; m="${m//:/_}"
    grep -qxF "bluez_card.$m" <<< "$cards" || { echo "bt-audio-default: stale default $kind $cfg"; put_back "$kind" "$list" "$other"; }
  fi
  [ -n "${!k}" ] || printf -v "$p" '%s' ""
}

put_back() {  # $1 kind, $2 its node list, $3 another connected headset's node ("" = none)
  local p="prev_$1" fb="BT_FALLBACK_${1^^}"
  if [ -n "$3" ]; then set_default "$1" "$3"
  elif [ -n "${!p}" ] && grep -qxF "${!p}" <<< "$2"; then set_default "$1" "${!p}"
  elif [ -n "${!fb:-}" ]; then set_default "$1" "${!fb}"
  else echo "bt-audio-default: nothing to put back as the default $1"; fi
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
  pending=$retry due=$((${EPOCHREALTIME//[.,]/} + 1000000))   # an unknown configured default: again in 1 s (10 times at most)
  # The 1 s debounce is timed from the last relevant event, not from a quiet line: the client events never stop (F1).
  exec 3< <(exec pactl subscribe 2>/dev/null)
  while :; do
    to=3600
    if [ $pending = 1 ]; then
      left=$((due - ${EPOCHREALTIME//[.,]/}))
      if [ $left -le 0 ]; then
        reconcile
        pending=$retry due=$((${EPOCHREALTIME//[.,]/} + 1000000))
        continue
      fi
      printf -v to '%d.%06d' $((left / 1000000)) $((left % 1000000))
    fi
    if IFS= read -r -t "$to" line <&3; then
      case "$line" in
        *"'new' on card #"* | *"'remove' on card #"* | *"'new' on sink #"* | *"'remove' on sink #"* | \
        *"'new' on source #"* | *"'remove' on source #"*) pending=1; due=$((${EPOCHREALTIME//[.,]/} + 1000000)) ;;
      esac
    else
      [ $? -gt 128 ] || break  # EOF: the server went away; > 128 = the debounce timeout
    fi
  done
  exec 3<&-
  echo "bt-audio-default: pactl subscribe ended, waiting for the server"
  sleep 1
done
