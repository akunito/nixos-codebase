#!/usr/bin/env bash
set -uo pipefail


PATH="$HOME/.nix-profile/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:$PATH"

SWAYMSG="$(command -v swaymsg 2>/dev/null || true)"
JQ="$(command -v jq 2>/dev/null || true)"
SWAYSOME="$(command -v swaysome 2>/dev/null || true)"

[ -n "$SWAYMSG" ] && [ -n "$JQ" ] && [ -n "$SWAYSOME" ] || exit 0

"$SWAYSOME" init 1 >/dev/null 2>&1 || true
"$SWAYSOME" rearrange-workspaces >/dev/null 2>&1 || true

orphans="$("$SWAYMSG" -t get_workspaces 2>/dev/null \
  | "$JQ" -r '.[] | select(.num>=1 and .num<=10) | "\(.name)\t\(.output)"')"

[ -n "$orphans" ] || exit 0

while IFS="$(printf '\t')" read -r wsname output; do
  [ -n "$wsname" ] || continue

  base="$("$SWAYMSG" -t get_workspaces 2>/dev/null \
    | "$JQ" -r --arg o "$output" \
      '[.[] | select(.output==$o and .num>=11) | ((.num/10)|floor)*10] | min // empty')"
  [ -n "$base" ] || continue

  target=$((base + 1))

  ids="$("$SWAYMSG" -t get_tree 2>/dev/null \
    | "$JQ" -r --arg w "$wsname" \
      '.. | select(.type?=="workspace" and .name==$w)
            | [recurse(.nodes[]?, .floating_nodes[]?)
               | select(.type=="con" or .type=="floating_con") | .id] | .[]')"
  for id in $ids; do
    "$SWAYMSG" "[con_id=$id] move container to workspace number $target" >/dev/null 2>&1 || true
  done
done <<< "$orphans"

exit 0
