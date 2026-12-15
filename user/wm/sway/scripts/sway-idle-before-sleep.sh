#!/usr/bin/env bash
# Locker for swayidle's before-sleep and logind's Lock (sway-sleep-lock.service), moved out of swayfx-config.nix.
# Skip if a locker is already running (the idle lock timeout usually fires
# long before the suspend timeout): a second swaylock instance fights for
# the same lock surfaces — known black-screen failure mode, same guard as
# swaylock-with-grace.sh.
if pgrep -x swaylock >/dev/null 2>&1; then
  exit 0
fi
# --daemonize: swayidle runs with -w, so a foreground locker would block
# swayidle's event loop (including the after-resume monitor/wallpaper
# restore) until unlock, and hold the sleep inhibitor for the full
# logind InhibitDelayMaxSec on every manual suspend.
exec swaylock --daemonize --clock --indicator --indicator-radius 100 --indicator-thickness 7 --effect-vignette 0.5:0.5 --ring-color bb00cc --key-hl-color 880033 --font 'JetBrainsMono Nerd Font Mono' --color 000000
