#!/usr/bin/env bash
set -euo pipefail

# Rofi script-mode: power actions with icons.
# - Called with no args: prints menu entries.
# - Called with 1+ args: executes the selected entry.

# Make PATH reliable for systemd/Waybar contexts too
PATH="$HOME/.nix-profile/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:$PATH"

SWAYMSG_BIN="$(command -v swaymsg 2>/dev/null || true)"
SYSTEMCTL_BIN="$(command -v systemctl 2>/dev/null || true)"
SWAYLOCK_BIN="$(command -v swaylock 2>/dev/null || true)"
SWAYLOCK_GRACE_BIN="$(command -v swaylock-with-grace 2>/dev/null || true)"

[ -n "$SYSTEMCTL_BIN" ] || SYSTEMCTL_BIN="/run/current-system/sw/bin/systemctl"
[ -n "$SWAYMSG_BIN" ] || SWAYMSG_BIN="/run/current-system/sw/bin/swaymsg"
GRACEFUL_QUIT="${GRACEFUL_QUIT:-$HOME/.config/sway/scripts/graceful-quit.sh}"

# Browsers die uncleanly when sway goes down under them (see graceful-quit.sh). Detached so rofi
# exits and releases the keyboard before the Quit shortcut is typed; timeout so a wedged compositor
# cannot swallow the reboot/poweroff. Must stay above graceful-quit's HARD (20 s) + its setup (rofi wait
# up to 2 s, ~0.5 s per Quit sent), or it cuts the wait for a quitting Zen short (AINF-555).
quit_apps_then() {
  setsid -f bash -c '[ -x "$1" ] && timeout 30 "$1"; shift; exec "$@"' _ "$GRACEFUL_QUIT" "$@" >/dev/null 2>&1 </dev/null
}

print_item() {
  local label="$1"
  local icon="$2"
  # Rofi dmenu icon hint: <label>\0icon\x1f<icon-name>
  printf '%s\0icon\x1f%s\n' "$label" "$icon"
}

if [ "$#" -eq 0 ]; then
  print_item "Lock" "system-lock-screen"
  print_item "Logout" "system-log-out"
  print_item "Restart" "system-reboot"
  print_item "Shutdown" "system-shutdown"
  print_item "Suspend" "system-suspend"
  print_item "Hibernate" "system-hibernate"
  exit 0
fi

CHOICE="$1"

case "$CHOICE" in
  Lock)
    # Route through swaylock-with-grace (same as the Mod4+l keybind): single-instance
    # guard, DPMS pre-warm, --daemonize and --color 000000 all apply uniformly.
    if [ -n "$SWAYLOCK_GRACE_BIN" ]; then
      "$SWAYLOCK_GRACE_BIN"
    elif [ -n "$SWAYLOCK_BIN" ]; then
      # Fallback: guarded + daemonized raw swaylock.
      # --color 000000 (NOT --screenshots): screencopy can fail when monitors are
      # mid-DPMS-cycle, leaving the lock surfaces broken. Mirrors swaylock-with-grace.sh.
      pgrep -x swaylock >/dev/null 2>&1 || \
        "$SWAYLOCK_BIN" --daemonize --clock --indicator --indicator-radius 100 --indicator-thickness 7 \
          --effect-vignette 0.5:0.5 --ring-color bb00cc --key-hl-color 880033 --color 000000
    fi
    ;;
  Logout)
    quit_apps_then "$SWAYMSG_BIN" exit
    ;;
  Restart)
    quit_apps_then "$SYSTEMCTL_BIN" reboot
    ;;
  Shutdown)
    quit_apps_then "$SYSTEMCTL_BIN" poweroff
    ;;
  Suspend)
    "$SYSTEMCTL_BIN" suspend
    ;;
  Hibernate)
    "$SYSTEMCTL_BIN" hibernate
    ;;
  *)
    # Unknown input (e.g. user typed custom text)
    exit 0
    ;;
esac


