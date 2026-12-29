#!/usr/bin/env bash

set -euo pipefail

PATH="$HOME/.nix-profile/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:$PATH"

SWAYMSG_BIN="$(command -v swaymsg 2>/dev/null || true)"
JQ_BIN="$(command -v jq 2>/dev/null || true)"

[ -n "$SWAYMSG_BIN" ] || { echo "workspace-utils: swaymsg not found" >&2; exit 1; }
[ -n "$JQ_BIN" ] || { echo "workspace-utils: jq not found" >&2; exit 1; }

TARGET='
    . as $all | first(.[] | select(.focused)) | .output as $output | .num as $n
    | (if $n < 0 then "\($to)_on_output" else
        (($n - 1) / 10 | trunc * 10 + 1) as $first | ($first + 9) as $last
        | (if $to == "next" then (if $n >= $last then $first else $n + 1 end)
           else (if $n <= $first then $last else $n - 1 end) end) as $new
        | if any($all[]; .num == $new) and all($all[]; .name != "\($new)") then "number \($new)" else "\($new)" end
      end), $output'

order() {
    local said rc=0
    said="$("$SWAYMSG_BIN" "$3" 2>&1)" || rc=$?
    [ "$rc" != 0 ] || return 0
    echo "workspace-$1-$2: $("$JQ_BIN" -r '.[] | .error // empty' <<< "$said" 2>/dev/null || echo "$said")" >&2
    exit "$rc"
}

go() {
    local found
    mapfile -t found < <("$SWAYMSG_BIN" -t get_workspaces 2>/dev/null | "$JQ_BIN" -r --arg to "$2" "$TARGET" 2>/dev/null)
    if [ ${#found[@]} -lt 2 ]; then
        echo "workspace-$1-$2: sway did not say which workspace has the focus" >&2
        exit 1
    fi
    if [ "$1" = nav ]; then
        order "$1" "$2" "workspace ${found[0]}"
    else
        order "$1" "$2" "focus output \"${found[1]}\""
        order "$1" "$2" "move container to workspace ${found[0]}"
    fi
}
