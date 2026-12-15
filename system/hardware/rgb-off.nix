{ pkgs, lib, systemSettings, ... }:

# One-shot OpenRGB call re-run at boot, after every resume and on hotplug of rgbOffUsbDevices: the MSI
# GPU and Gigabyte IT5702 controllers lose the setting on power loss, Razer devices fall back to the
# onboard effect on USB re-enumeration. No openrgb server is kept running (services.hardware.openrgb
# would). Device args come from the profile because OpenRGB device names and supported modes differ
# per board/card; "off" is the usual intent but any openrgb args work (DESK paints the Tartarus).
let
  openrgb = pkgs.openrgb;
  args = systemSettings.rgbOffOpenrgbArgs or [ ];
  # [ { id = "vvvv:pppp"; args = [ … ]; } ]: removable devices. Their args are appended only while the
  # id is on the USB bus — openrgb aborts the WHOLE call on one missing `-d` ("Cannot find device",
  # exit 255), which failed every DESK deploy with the Tartarus unplugged (2026-11-09).
  usbDevices = systemSettings.rgbOffUsbDevices or [ ];
  usbIds = map (d: lib.toLower d.id) usbDevices;
  # One openrgb call, not one per device: every call rescans all i2c/HID controllers (~1.3 s).
  deviceBlock = d:
    let p = lib.splitString ":" (lib.toLower d.id); in
    ''usb_present ${builtins.elemAt p 0} ${builtins.elemAt p 1} && args+=(${lib.escapeShellArgs (d.args or [ ])})'';
  runScript = pkgs.writeShellScript "rgb-off" ''
    usb_present() {
      local d v p
      for d in /sys/bus/usb/devices/*; do
        [[ -r $d/idVendor ]] || continue
        read -r v < "$d/idVendor"; read -r p < "$d/idProduct"
        [[ $v == "$1" && $p == "$2" ]] && return 0
      done
      return 1
    }
    args=(${lib.escapeShellArgs args})
    base_n=''${#args[@]}
    ${lib.concatMapStringsSep "\n" deviceBlock usbDevices}
    (( ''${#args[@]} )) || exit 0
    (( ''${#args[@]} == base_n )) && exec ${openrgb}/bin/openrgb --noautoconnect "''${args[@]}"
    # In sysfs but not seen by openrgb (hidraw not bound yet at boot/resume, re-enumerated mid-scan):
    # keep the fixed devices instead of losing them too; the device's own hotplug re-runs the unit.
    ${openrgb}/bin/openrgb --noautoconnect "''${args[@]}" && exit 0
    echo "rgb-off: openrgb failed with the USB devices' args, retrying with the fixed args only" >&2
    (( base_n )) || exit 0
    exec ${openrgb}/bin/openrgb --noautoconnect "''${args[@]:0:base_n}"
  '';
  # Matches the USB device node only (interfaces carry no idVendor), one start per plug.
  udevRule = id:
    let p = lib.splitString ":" id; in
    ''ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="${builtins.elemAt p 0}", ATTR{idProduct}=="${builtins.elemAt p 1}", TAG+="systemd", ENV{SYSTEMD_WANTS}+="rgb-off.service"'';
in
{
  config = lib.mkIf (args != [ ] || usbDevices != [ ]) {
    boot.kernelModules = [ "i2c-dev" ];
    services.udev.packages = [ openrgb ];
    services.udev.extraRules = lib.concatMapStringsSep "\n" udevRule usbIds;

    systemd.services.rgb-off = {
      description = "Switch RGB lighting off (OpenRGB)";
      wantedBy = [ "multi-user.target" "suspend.target" ];
      # GPU RGB sits on the NVIDIA driver's i2c adapters; nvidia-resume re-creates them after S3.
      after = [ "systemd-modules-load.service" "nvidia-persistenced.service" "nvidia-resume.service" "suspend.target" ];
      environment.QT_QPA_PLATFORM = "offscreen";
      serviceConfig = {
        Type = "oneshot";
        # false: suspend.target only re-starts units that went inactive.
        RemainAfterExit = false;
        TimeoutStartSec = 120;
        # hotplug: hidraw of a freshly enumerated device is not open-able the same instant.
        # Only with rgbOffUsbDevices: NAS boot measured 3.35 s = this 2 s + openrgb 1.3 s, and
        # rgb-off (oneshot, no RemainAfterExit) gates multi-user.target.
        ExecStartPre = lib.mkIf (usbIds != [ ]) "${pkgs.coreutils}/bin/sleep 2";
        ExecStart = runScript;
      };
    };
  };
}
