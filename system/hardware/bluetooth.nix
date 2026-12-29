{ systemSettings, lib, options, pkgs, ... }:

let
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
      echo 1 > "$r/soft" && echo "$n" >> ${btBlockState}/names && echo "blocked $n"
    done
  '';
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
  hardware.bluetooth = {
    enable = true;
    powerOnBoot = systemSettings.bluetoothPowerOnBoot or true;
    settings.General = {
      Experimental = true;

      Privacy = "device";
      JustWorksRepairing = "never";
    };
  };
  services.blueman = {
    enable = true;
  }
  // lib.optionalAttrs (options.services.blueman ? withApplet) {
    withApplet = false;
  };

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
