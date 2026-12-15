# usb-wake-guard — keep chosen USB devices from waking the machine, and log what woke it.
#
# DESK 2026-11-24: three wakes from S3 in one evening (21:12, 21:25, 22:20), none in the nights
# before. Attribution from the per-device counters (power/wakeup_last_time_ms, CLOCK_MONOTONIC)
# against the kernel's suspend-entry / "Low-level resume complete" stamps: 21:12 = K11 Max
# (357721.25 in 357717.82-357723.07; Diego unlocked 12 s later, likely his own key), 22:20 = Razer
# DeathAdder V3 (359071.93 in 359069.42-359073.25, unattended), 21:25 = no counter moved. Both
# events land 1-3 s before resume complete, so they may be input during suspend entry rather than
# in S3; monotonic vs printk clock skew after days of uptime is a few s at most (not measured).
# pm_wakeup_irq cannot tell them apart: both sit on xHCI 14:00.4, IRQ 31 = PME of root port
# 00:08.1, shared with PCIe bwctrl and firing while awake too — the counter diff below is the
# attribution, the IRQ only a correlate. The kernel enables wake on any boot-keyboard interface
# (the Razer has one, interface 1.2). Hubs 7-1/7-1.3 and the root hubs are wake=disabled; device
# remote wakeup still crosses them. The C920 hub (7-1.4) replugged during two sleeps; resume-time
# stamps of hotplug prove nothing about causation.
#
# Pre-sleep, not udev: usbhid enables wakeup when it binds the interface, after the usb_device add
# uevent, so an add-time rule can lose that race; the kernel reads power/wakeup at suspend, so
# writing it just before every sleep wins, replugs included. Disabling unregisters the device's
# wakeup source (its counters vanish).
# Logs: journalctl -u usb-wake-guard-pre-sleep -u usb-wake-guard-resume. After a hibernate or a
# suspend that failed early the "woken by" line is stale or meaningless.
# Dedicated sleep.target units, not powerManagement.resumeCommands (no-op when
# powerManagement.enable = false, see wol.nix).
#
# Flags: usbWakeGuardEnable, usbWakeGuardNoWakeDevices ("vid:pid" list, lowercase hex).
{ lib, pkgs, systemSettings, ... }:

let
  devices = systemSettings.usbWakeGuardNoWakeDevices or [ ];
  ids = lib.concatStringsSep " " devices;
  snap = "/run/usb-wake-guard/before";

  # "<sysfs name> <vid:pid> <wakeup_active_count>" for every device with a registered wakeup source
  counters = ''
    for d in /sys/bus/usb/devices/*; do
      [ -r "$d/power/wakeup_active_count" ] && [ -r "$d/idVendor" ] || continue
      c="$(<"$d/power/wakeup_active_count")"; [ -n "$c" ] || continue
      echo "''${d##*/} $(<"$d/idVendor"):$(<"$d/idProduct") $c"
    done
  '';

  preSleep = pkgs.writeShellScript "usb-wake-guard-pre-sleep" ''
    ids=" ${ids} "
    for d in /sys/bus/usb/devices/*; do
      [ -r "$d/idVendor" ] && [ -w "$d/power/wakeup" ] || continue
      id="$(<"$d/idVendor"):$(<"$d/idProduct")"
      case "$ids" in *" $id "*) ;; *) continue ;; esac
      [ "$(<"$d/power/wakeup")" = enabled ] || continue
      echo disabled > "$d/power/wakeup" && echo "wake off: $id ''${d##*/}"
    done
    mkdir -p ${dirOf snap}
    { ${counters} } > ${snap}
    exit 0
  '';

  postResume = pkgs.writeShellScript "usb-wake-guard-post-resume" ''
    irq="$(cat /sys/power/pm_wakeup_irq 2>/dev/null)"
    if [ -n "$irq" ]; then
      line="$(${pkgs.gawk}/bin/awk -v n="$irq:" '$1 == n { for (i = 2; i <= NF && $i ~ /^[0-9]+$/; i++) $i = ""; $1 = ""; gsub(/^ +| +$/, ""); gsub(/  +/, " "); print; exit }' /proc/interrupts)"
      echo "wakeup IRQ: $irq ($line)"
    else
      echo "wakeup IRQ: none recorded"
    fi
    [ -r ${snap} ] || { echo "woken by USB: unknown (no pre-sleep snapshot)"; exit 0; }
    declare -A before
    while read -r name id c; do before[$name]=$c; done < ${snap}
    rm -f ${snap}
    found=
    while read -r name id c; do
      [ "$c" -gt "''${before[$name]:-0}" ] || continue
      echo "woken by USB: $id $name (wakeup events ''${before[$name]:-0} -> $c)"; found=1
    done < <(${counters})
    [ -n "$found" ] || echo "woken by USB: no device counter moved"
  '';

  sleepServices = [
    "systemd-suspend.service"
    "systemd-hibernate.service"
    "systemd-hybrid-sleep.service"
    "systemd-suspend-then-hibernate.service"
  ];
in
{
  assertions = [{
    assertion = lib.all (s: builtins.match "[0-9a-f]{4}:[0-9a-f]{4}" s != null) devices;
    message = "usbWakeGuardNoWakeDevices: every entry must be \"vid:pid\" in lowercase hex (sysfs spelling), got ${builtins.toJSON devices}";
  }];

  systemd.services.usb-wake-guard-pre-sleep = {
    description = "Disable USB wakeup on the devices listed in usbWakeGuardNoWakeDevices before sleep";
    before = [ "sleep.target" ];
    wantedBy = [ "sleep.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${preSleep}";
    };
  };

  systemd.services.usb-wake-guard-resume = {
    description = "Log which IRQ and which USB device woke the system";
    after = sleepServices;
    wantedBy = [ "sleep.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "-${postResume}";
    };
  };
}
