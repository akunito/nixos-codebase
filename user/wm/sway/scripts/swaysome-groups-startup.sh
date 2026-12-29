#!/usr/bin/env bash
set -uo pipefail


PATH="$HOME/.nix-profile/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:$PATH"

SWAYMSG="$(command -v swaymsg 2>/dev/null || true)"
JQ="$(command -v jq 2>/dev/null || true)"
SETUP="$HOME/.config/sway/scripts/swaysome-groups-setup.sh"

[ -n "$SWAYMSG" ] && [ -n "$JQ" ] && [ -x "$SETUP" ] || exit 0

for delay in 2 3 5; do
  sleep "$delay"
  if "$SWAYMSG" -t get_workspaces 2>/dev/null \
     | "$JQ" -e 'any(.[]; .num>=1 and .num<=10)' >/dev/null 2>&1; then
    "$SETUP" >/dev/null 2>&1 || true
  fi
done

exit 0
