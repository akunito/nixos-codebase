# Lid open when sleep started + closed after the wake = the wake came from closing the lid: sleep again.
# LID wakes on both edges (X13 2026-10-31: 14:52:47, 15:00:03, 15:01:09), wanted for opening, and irq 7
# is shared with the power key, so the wake source cannot tell them apart. Closed at entry = clamshell
# woken on purpose, never re-suspended; the re-suspend records "closed", which bounds it to one per close.
# Triggered from the targets, not a post hook: post also fires at the suspend-then-hibernate RTC stage.
# Without the 10 s resume stall (amd-pmc-smi-quirk.nix) a ~3-4 s slow close still re-sleeps: lid closed 0.7 s
# before the re-suspend, ~4.5 s until asleep (measured X13 2026-10-31). Not preventing the wake itself: masking
# pinctrl-amd pins needs a kernel rebuild and GPIO 0 also fires on key wakes, so it could block wanted wakes.
{ lib, pkgs, systemSettings, ... }:

let
  record = "/run/lid-wake-resleep";
  hook = pkgs.writeShellScript "lid-wake-resleep-hook" ''
    [ "$1" = pre ] || exit 0
    : > ${record}
    read -r _ state < "$(echo /proc/acpi/button/lid/*/state)" || exit 0
    echo "$state $2 $SYSTEMD_SLEEP_ACTION" > ${record}
  '';
  resleep = pkgs.writeShellScript "lid-wake-resleep" ''
    read -r at_entry verb action < ${record} || exit 0
    ${pkgs.coreutils}/bin/rm -f ${record}
    [ "$at_entry" = open ] || exit 0
    [ "$action" != hibernate ] || exit 0
    case "$verb" in suspend|suspend-then-hibernate) ;; *) exit 0 ;; esac
    lid=$(echo /proc/acpi/button/lid/*/state)
    closed=0
    for _ in 1 2 3 4; do
      # A oneshot frozen mid-poll by a new suspend must not act after that thaw.
      [ "$(${pkgs.systemd}/bin/busctl --timeout=2 get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager PreparingForSleep 2>/dev/null)" = "b true" ] && exit 0
      read -r _ state < "$lid" || exit 0
      if [ "$state" = closed ]; then closed=$((closed + 1)); else closed=0; fi
      [ "$closed" -ge 2 ] && break
      ${pkgs.coreutils}/bin/sleep 0.5
    done
    [ "$closed" -ge 2 ] || exit 0
    echo "lid closed since sleep started: $verb again"
    ${pkgs.systemd}/bin/systemctl "$verb" || echo "refused (the lid handler got there first?)"
  '';
in
lib.mkIf (systemSettings.lidWakeResleepEnable or false) {
  environment.etc."systemd/system-sleep/lid-wake-resleep" = {
    source = hook;
    mode = "0755";
  };
  systemd.services.lid-wake-resleep = {
    description = "Suspend again when closing the lid woke the machine";
    after = [ "suspend.target" "suspend-then-hibernate.target" ];
    wantedBy = [ "suspend.target" "suspend-then-hibernate.target" ];
    unitConfig = { StartLimitIntervalSec = 120; StartLimitBurst = 5; };
    serviceConfig = { Type = "oneshot"; ExecStart = resleep; };
  };
}
