{ systemSettings, lib, options, pkgs, ... }:

let
  # bluetoothBlockDuringSleep (AINF-482, LAPTOP_YOGA Intel 8265 8087:0a2b, measured 2026-12-07 over 20 resumes):
  # after every S3 sleep longer than ~17 h (5 of 5: 1020-1186 min; 0 of 15 at <= 649 min) the controller answers
  # resume with "Hardware error 0x0c" / "Opcode 0x0c1a failed: -110". The hci PM_POST_SUSPEND notifier waits out
  # that 2 s HCI timeout, and systemd-sleep thaws user.slice only after it: desktop frozen +2.2 s, once a reset
  # chain to +9 s. A soft-blocked hci is closed, so the notifier sends nothing. Only hci* rfkills: tpacpi_bluetooth_sw
  # cuts the radio through the EC (untested). Tested 2026-12-07 on YOGA: hci0 blocked -> bluetoothd Powered: no,
  # 20 s suspend with no Bluetooth line in dmesg, unblock -> bluetoothd powered it back on by itself (UP RUNNING).
  # Only adapters bluetoothd reports Powered: BlueZ 5.86 rfkill.c calls btd_adapter_restore_powered on every unblock,
  # which powers the adapter on whatever it was before (Bluetooth that was off would come back on after each resume).
  # systemd-rfkill saves the blocked state: power lost while asleep, a failed hibernate resume, or a controller
  # re-registered during sleep (systemd-rfkill restores "blocked" after the unblock ran) leave it blocked; the KDE
  # toggle unblocks it. Not tested: hibernate, and power-on after a > 17 h sleep (the 8265 may fail there instead,
  # after the thaw: bluetoothd does not retry a failed power-on).
  btBlockState = "/run/bt-sleep-block";
  btSleepServices = [
    "systemd-suspend.service"
    "systemd-hibernate.service"
    "systemd-hybrid-sleep.service"
    "systemd-suspend-then-hibernate.service"
  ];
  btBlock = pkgs.writeShellScript "bt-sleep-block" ''
    mkdir -p ${btBlockState}
    for r in /sys/class/rfkill/rfkill*; do
      [ "$(<"$r/type")" = bluetooth ] && [ "$(<"$r/soft")" = 0 ] || continue
      n="$(<"$r/name")"; case "$n" in hci*) ;; *) continue ;; esac
      [ "$(busctl --timeout=2 get-property org.bluez "/org/bluez/$n" org.bluez.Adapter1 Powered 2>/dev/null)" = "b true" ] || { echo "skip $n (not powered)"; continue; }
      # Append: a names file left by an unblock that never ran must survive the next block.
      echo 1 > "$r/soft" && echo "$n" >> ${btBlockState}/names && echo "blocked $n"
    done
  '';
  # By name, not rfkill index: each reset re-creates hci0 under a new index (rfkill19 on YOGA after 15 days of resets).
  btUnblock = pkgs.writeShellScript "bt-sleep-unblock" ''
    [ -r ${btBlockState}/names ] || exit 0
    while read -r n; do
      for r in /sys/class/rfkill/rfkill*; do
        [ "$(<"$r/name")" = "$n" ] && [ "$(<"$r/soft")" = 1 ] && echo 0 > "$r/soft" && echo "unblocked $n"
      done
    done < <(sort -u ${btBlockState}/names)
    rm -f ${btBlockState}/names
  '';
in
{
  # Bluetooth
  # hardware.bluetooth.enable = true;
  hardware.bluetooth = {
    enable = true;
    powerOnBoot = systemSettings.bluetoothPowerOnBoot or true;
    settings.General = {
      Experimental = true; # show battery; bluetoothd keys are case-sensitive, lowercase logged "Unknown key experimental" and was ignored (2026-10-22)

      # https://www.reddit.com/r/NixOS/comments/1ch5d2p/comment/lkbabax/
      # for pairing bluetooth controller
      Privacy = "device";
      JustWorksRepairing = "always";
      Class = "0x000100";
      FastConnectable = true;
    };
  };
  services.blueman = {
    enable = true;
  }
  # Some nixpkgs revisions split blueman into `enable` + `withApplet`. When
  # that option exists we set withApplet=false so the applet is owned by Home
  # Manager (services.blueman-applet.enable in user/hardware/bluetooth.nix),
  # avoiding the dual systemd.user.services.blueman-applet ExecStart conflict.
  # When the option is absent (e.g. 25.11, and some 26.05pre revisions where
  # it was reverted) we omit it; HM's service still takes precedence because
  # it defines the unit with its own full ExecStart.
  # Gate on the option's actual existence rather than a lib.version string,
  # since unstable churns withApplet in/out independently of the version bump.
  // lib.optionalAttrs (options.services.blueman ? withApplet) {
    withApplet = false;
  };

  # Keep the USB Bluetooth adapter permanently powered.
  #
  # btusb is compiled with CONFIG_BT_HCIBTUSB_AUTOSUSPEND, so the adapter
  # runtime-suspends after 2s idle. On MediaTek MT7921/MT7922 that desyncs the
  # controller and host on the SCO (HFP) link: audio keeps playing but the
  # headset mic goes dead until the headset is power-cycled. Two knobs, because
  # either alone can be undone by the other:
  #   1. btusb.enable_autosuspend=n  -- stops btusb opting its devices in.
  #   2. udev power/control=on       -- pins it, overriding TLP / powertop,
  #                                     which re-enable autosuspend at runtime.
  # The udev rule matches the standard Bluetooth USB interface triplet
  # (class e0 / subclass 01 / protocol 01) rather than a vendor:product pair, so
  # it stays correct if the adapter is replaced.
  boot.extraModprobeConfig = lib.mkIf (systemSettings.bluetoothDisableUsbAutosuspend or false) ''
    options btusb enable_autosuspend=n
  '';

  services.udev.extraRules = lib.mkIf (systemSettings.bluetoothDisableUsbAutosuspend or false) ''
    ACTION=="add", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ENV{ID_USB_INTERFACES}=="*:e00101:*", TEST=="power/control", ATTR{power/control}="on"
  '';

  systemd.services = lib.mkIf (systemSettings.bluetoothBlockDuringSleep or false) {
    bt-sleep-block = {
      description = "Soft-block the hci Bluetooth controllers before sleep (bluetoothBlockDuringSleep)";
      before = [ "sleep.target" ];
      wantedBy = [ "sleep.target" ];
      path = [ pkgs.systemd pkgs.coreutils ];
      # The sysfs write is synchronous HCI traffic: a wedged controller must not keep a closed laptop awake.
      serviceConfig = { Type = "oneshot"; TimeoutStartSec = "20s"; ExecStart = "${btBlock}"; };
    };
    bt-sleep-unblock = {
      description = "Unblock the Bluetooth controllers bt-sleep-block blocked";
      after = btSleepServices ++ [ "bt-sleep-block.service" ];
      wantedBy = [ "sleep.target" ];
      path = [ pkgs.coreutils ];
      serviceConfig = { Type = "oneshot"; ExecStart = "${btUnblock}"; };
    };
  };
}
