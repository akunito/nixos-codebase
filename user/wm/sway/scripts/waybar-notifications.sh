#!/usr/bin/env bash
set -euo pipefail

SWAYNC_BIN="${1:-swaync-client}"
OUTPUT_BIN="${2:-}"
OUTPUT_DIR="${3:-}"

watch_outputs() {
  local f word sig="" seen="" pending="" since=0 age file="${XDG_RUNTIME_DIR:-/tmp}/notification-output.seen"
  for f in "${NOTIFICATION_OUTPUT_DRM:-/sys/class/drm}"/card*-*/{status,enabled}; do
    word=""
    { read -r word < "$f"; } 2>/dev/null || true
    sig+="${word:0:1}"
  done
  { IFS=' ' read -r seen pending since < "$file"; } 2>/dev/null || true
  if [[ "$sig" == "$seen" ]]; then
    [[ -z "$pending" ]] || printf '%s\n' "$sig" > "$file" || true
  elif [[ "$sig" == "$pending" ]]; then
    age=$(( EPOCHSECONDS - ${since:-0} ))
    (( age < 0 || age >= 2 )) || return 0
    printf '%s\n' "$sig" > "$file" || return 0
    setsid -f "$OUTPUT_BIN" apply >/dev/null 2>&1 </dev/null || true
  else
    printf '%s %s %s\n' "${seen:--}" "$sig" "$EPOCHSECONDS" > "$file" || return 0
  fi
}

where="" pinned=""
if [[ -n "$OUTPUT_BIN" ]]; then
  watch_outputs
  effective="" label=""
  { IFS=$'\x1f' read -r effective _ label _ < "$OUTPUT_DIR/now"; } 2>/dev/null || true
  case "$effective" in
    pinned) pinned=pinned where="Notifications: $label" ;;
    fallback) pinned=pinned where="Notifications: where I am working, until the monitor is back ($label)" ;;
    *) where="Notifications: where I am working" ;;
  esac
  where=${where//&/"&amp;"} where=${where//</"&lt;"} where=${where//>/"&gt;"}
  where+=" | Middle click: change"
fi

if ! command -v "$SWAYNC_BIN" >/dev/null 2>&1; then
  printf '{"text":"","tooltip":"swaync-client not found","class":"hidden"}\n'
  exit 0
fi

count="$("$SWAYNC_BIN" -c -sw 2>/dev/null || echo 0)"
dnd="$("$SWAYNC_BIN" -D -sw 2>/dev/null || echo false)"
inhibited="$("$SWAYNC_BIN" -I -sw 2>/dev/null || echo false)"

count="${count//[^0-9]/}"
[[ -n "$count" ]] || count=0

if [[ "$count" == "0" && -z "$pinned" ]]; then
  printf '{"text":"","tooltip":"","class":"hidden"}\n'
  exit 0
fi

bell=""
dnd_icon=""
dot=""

icon="$bell"
if [[ "$dnd" == "true" ]]; then
  icon="$dnd_icon"
fi

text="${icon}"

tip="Notifications: ${count}"
if [[ "$dnd" == "true" ]]; then
  tip="${tip} | DND: on"
else
  tip="${tip} | DND: off"
fi
if [[ "$inhibited" == "true" ]]; then
  tip="${tip} | Inhibited: yes"
fi
tip="${tip} | Click: open panel | Right click: clear"

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

class='"notification"'
if [[ -n "$pinned" ]]; then
  class='["notification","pinned"]'
  [[ "$count" != "0" ]] || class='["pinned"]'
fi

tip="$(json_escape "$tip")"
[[ -z "$where" ]] || tip+="\\n$(json_escape "$where")"

printf '{"text":"%s","tooltip":"%s","class":%s}\n' "$(json_escape "$text")" "$tip" "$class"

