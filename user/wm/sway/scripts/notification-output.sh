#!/usr/bin/env bash
set -uo pipefail

PATH="$PATH:$HOME/.nix-profile/bin:/run/current-system/sw/bin"
DIR="${NOTIFICATION_OUTPUT_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/notification-output}"
BASE="${NOTIFICATION_OUTPUT_BASE:-${XDG_CONFIG_HOME:-$HOME/.config}/swaync/config.json}"
DEFAULT="${NOTIFICATION_OUTPUT_DEFAULT:-}"
SELF="${NOTIFICATION_OUTPUT_CMD:-$0}"
AUTO_LABEL="Where I am working"
SEP=$'\x1f'

redraw=0
die() {
  printf 'notification-output: %s\n' "$1" >&2
  if [ "$redraw" = 1 ]; then redraw=0; reload 2>/dev/null; fi
  exit "${2:-1}"
}

read_now() {
  eff="" now_name="" now_label="" now_id=""
  [ -r "$DIR/now" ] && IFS=$SEP read -r eff now_name now_label now_id < "$DIR/now"
  return 0
}

if [ "${1:-}" = is ]; then
  read_now
  case "${2:-}" in
    auto) [ "${eff:-auto}" = auto ] && echo true || echo false ;;
    *) [ "$eff" != auto ] && [ -n "$now_name" ] && [ "$now_name" = "${2:-}" ] && echo true || echo false ;;
  esac
  exit 0
fi

write() {
  local tmp
  tmp="$(mktemp "$DIR/.tmp.XXXXXX")" || return 1
  if cat > "$tmp" && mv -f "$tmp" "$1"; then return 0; fi
  rm -f "$tmp"
  return 1
}

take_lock() {
  mkdir -p "$DIR" || die "cannot create $DIR"
  exec 9> "$DIR/lock" || die "cannot open $DIR/lock"
  flock -w "$1" 9 || return 1
}

get_outputs() {
  timeout -k 1 1 swaymsg -r -t get_outputs 2>/dev/null 9>&- | jq -ce 'map(select(.active))' 2>/dev/null
}

read_choice() {
  jq -ces 'select(length == 1) | .[0] | select(type == "object" and (.mode == "auto" or (.mode == "pinned" and (.id | type == "string" and . != ""))))' \
    "$DIR/choice.json" 2>/dev/null || echo null
}

# shellcheck disable=SC2016
RESOLVE='
  def norm: gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "");
  def id: if (.make // "Unknown") == "Unknown" and (.model // "Unknown") == "Unknown" then .name else "\(.make) \(.model) \(.serial)" | norm end;
  def orient: if .rect.height > .rect.width then "vertical" else "horizontal" end;
  def model: (.model // "" | norm) as $m | if $m == "" or $m == "Unknown" then .name else $m end;
  sort_by(.name) as $outs
  | [ $outs[] | . as $o
      | [$outs[] | select(orient == ($o | orient))] as $same
      | [$same[] | select(model == ($o | model))] as $twins
      | { name, id: id, power: (.power != false),
          label: ("Only monitor " + orient
                  + if ($twins | length) > 1 then " (\(model), \(.name))" elif ($same | length) > 1 then " (\(model))" else "" end) } ] as $all
  | ($choice // if $default != "" then { mode: "pinned", id: ($default | norm) } else { mode: "auto" } end) as $c
  | (if $c.mode == "auto" then null
     else [$all[] | select(.id == $c.id or .name == $c.id)] | (map(select(.name == $now_name))[0] // .[0]) end) as $hit
  | ($now_id != "" and $now_id == $c.id) as $known
  | { mode: $c.mode, id: ($c.id // null), default: (if $default == "" then null else $default end), chosen: ($choice != null),
      effective: (if $c.mode == "auto" then "auto" elif $hit then "pinned" else "fallback" end),
      output: (if $c.mode == "auto" then ""
               elif $hit then $hit.name
               elif $known and ([$all[] | select(.name == $now_name)] | length) == 0 then $now_name
               else "" end),
      label: (if $c.mode == "auto" then $auto_label
              elif $hit then $hit.label
              elif $known then $now_label
              else "Only \($c.id)" end) }
  | . as $r
  | .places = ([$all[] | . + { active: ($r.effective == "pinned" and .name == $r.output), connected: true }]
               + (if $r.effective == "fallback" then [{ name: $r.output, id: $r.id, label: "\($r.label) (disconnected)", active: true, connected: false }] else [] end)
               + [{ name: "auto", id: null, label: $auto_label, active: ($r.mode == "auto"), connected: true }])'

resolve() {
  read_now
  jq -ce --argjson choice "$2" --arg default "$DEFAULT" --arg auto_label "$AUTO_LABEL" \
    --arg now_name "$now_name" --arg now_label "$now_label" --arg now_id "$now_id" "$RESOLVE" <<< "$1"
}

# shellcheck disable=SC2016
OFF='
  .output as $o
  | if .effective == "pinned" and any(.places[]; .name == $o and .power == false) then .label += " (off)" else . end
  | .places |= map(if .power == false then .label += " (off)" else . end)'

# shellcheck disable=SC2016
CONFIG='
  ."notification-window-preferred-output" = $r.output
  | if ."widget-config"."buttons-grid#notification-output" then
      ."widget-config"."buttons-grid#notification-output".actions =
        [ $r.places[]
          | select(.connected == false or (.name | test("^[A-Za-z0-9._-]+$")))
          | { label, type: "toggle", active,
              command: (if .connected == false then "\($self) apply --reload"
                        elif .name == "auto" then "\($self) auto"
                        else "\($self) set \(.name)" end),
              "update-command": (if .connected == false then "echo true" else "\($self) is \(.name)" end) } ]
    else . end'

reload() {
  if timeout -k 1 2 swaync-client -R -sw < /dev/null > /dev/null 2>&1 9>&-; then rm -f "$DIR/pending"; else : > "$DIR/pending"; fi
}

apply() {
  local r new force=0
  if [ -z "$1" ] && [ "$2" = start ] && jq -e . "$DIR/config.json" > /dev/null 2>&1; then
    echo "notification-output: sway does not answer, swaync starts with the last config" >&2
    rm -f "$DIR/pending"
    return 0
  fi
  read_now
  r="$(resolve "${1:-[]}" "$(read_choice)")" || die "cannot work out the place"
  new="$(jq -e --argjson r "$r" --arg self "$SELF" "$CONFIG" "$BASE" 2>/dev/null)" || die "no usable base config in $BASE"
  if [ "$2" = reload ] || [ -e "$DIR/pending" ]; then force=1; fi
  if [ ! -r "$DIR/config.json" ] || [ "$new" != "$(< "$DIR/config.json")" ]; then
    printf '%s\n' "$new" | write "$DIR/config.json" || die "cannot write $DIR/config.json"
    force=1
  fi
  jq -r '[.effective, .output, .label, (.id // "")] | join("\u001f")' <<< "$r" | write "$DIR/now" || die "cannot write $DIR/now"
  if [ "$2" = start ]; then rm -f "$DIR/pending"; elif [ "$force" = 1 ]; then reload; fi
}

choose() {
  printf '%s\n' "$1" | write "$DIR/choice.json" || die "cannot write $DIR/choice.json"
}

cmd="${1:-status}"
[ "$#" -gt 0 ] && shift
arg="" when=""
for a in "$@"; do
  case "$a" in
    --reload) when=reload ;;
    --before-start) when=start ;;
    -*) die "unknown option $a" 64 ;;
    *) [ -z "$arg" ] || die "one argument at most" 64; arg="$a" ;;
  esac
done

case "$cmd" in
  status)
    outs="$(get_outputs)" || outs="[]"
    owner="$(timeout -k 1 1 busctl --user call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus GetConnectionUnixProcessID s org.erikreider.swaync.cc 2>/dev/null)"
    swaync=none
    if [ -n "$owner" ]; then
      swaync=other
      while IFS= read -r -d '' word; do [ "$word" != "$DIR/config.json" ] || swaync=ours; done 2>/dev/null < "/proc/${owner##* }/cmdline"
    fi
    resolve "$outs" "$(read_choice)" | jq -ce --arg s "$swaync" "$OFF | . + {swaync: \$s}" || die "cannot work out the place"
    ;;
  apply)
    if [ "$when" = start ]; then take_lock 1 || exit 0; else take_lock 5 || die "busy"; fi
    outs="$(get_outputs)" || outs=""
    [ -n "$outs" ] || [ "$when" = start ] || die "sway does not answer, nothing changed"
    apply "$outs" "$when"
    ;;
  set)
    [ -n "$arg" ] || die "set what?" 64
    redraw=1
    take_lock 5 || die "busy"
    outs="$(get_outputs)" || die "sway does not answer, nothing changed"
    hit="$(resolve "$outs" null | jq -ce --arg a "$arg" '($a | gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "")) as $n
      | .places | map(select(.id != null and .connected and (.name == $a or .id == $n)))[0] // empty')" \
      || die "no monitor '$arg'; connected: $(jq -r 'map(.name) | join(", ")' <<< "$outs")"
    choose "$(jq -c '{version: 1, mode: "pinned", id}' <<< "$hit")"
    jq -r '["pinned", .name, .label, .id] | join("\u001f")' <<< "$hit" | write "$DIR/now" || die "cannot write $DIR/now"
    apply "$outs" reload
    ;;
  auto | toggle)
    redraw=1
    take_lock 5 || die "busy"
    choice="$(read_choice)"
    outs="$(get_outputs)" || outs="[]"
    cur="$(resolve "$outs" "$choice")" || die "cannot work out the place"
    if [ "$cmd" = auto ] || [ "$(jq -r .mode <<< "$cur")" = pinned ]; then
      choose "$(jq -c '{version: 1, mode: "auto", id}' <<< "$cur")"
    else
      id="$(jq -r --arg d "$DEFAULT" 'if $d != "" then ($d | gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "")) else (.id // "") end' <<< "$cur")"
      [ -n "$id" ] || die "no default monitor and none chosen before: use set"
      choose "$(jq -nc --arg id "$id" '{version: 1, mode: "pinned", id: $id}')"
    fi
    apply "$outs" reload
    ;;
  menu)
    command -v rofi > /dev/null 2>&1 || die "no rofi"
    outs="$(get_outputs)" || die "sway does not answer"
    r="$(resolve "$outs" "$(read_choice)" | jq -ce "$OFF")" || die "cannot work out the place"
    active="$(jq -r '.places | map(.active) | index(true) // 0' <<< "$r")"
    n="$(jq -r '.places | length' <<< "$r")"
    pick="$(jq -r '.places[].label' <<< "$r" \
      | rofi -dmenu -i -no-custom -format i -p "Notifications" -a "$active" -selected-row "$active" -l "$n")" || exit 0
    [[ "$pick" =~ ^[0-9]+$ ]] || exit 0
    place="$(jq -r --argjson i "$pick" '.places[$i] // empty | if .connected then .name else "" end' <<< "$r")"
    case "$place" in
      "") exit 0 ;;
      auto) exec "$BASH" "$0" auto ;;
      *) exec "$BASH" "$0" set "$place" ;;
    esac
    ;;
  *) die "unknown command $cmd (status, set OUTPUT, auto, toggle, apply, menu)" 64 ;;
esac
