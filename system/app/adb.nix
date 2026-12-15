# Android Debug Bridge (adb / fastboot) host support
#
# Imported when systemSettings.developmentToolsEnable = true. The adb/fastboot
# binaries a shell actually uses come from user/app/development/development.nix
# (android-tools in home.packages, unstable channel); this module adds the
# system-wide copy plus a persistent adb server.
#
# USB permissions: nothing to do. The old `android-udev-rules` package was
# removed from nixpkgs on 2025-10-21, superseded by systemd's built-in uaccess
# rules — systemd 258 ships, in 70-uaccess.rules:
#   SUBSYSTEM=="usb", ENV{ID_USB_INTERFACES}=="*:dc0201:*|*:ff4201:*|*:ff4203:*"
# which ACL-grants the seat-local user access to adb (ff4201) and fastboot
# (ff4203) interfaces. There is no `adbusers` group any more; do not add one.
# uaccess only applies once logind has an active seat session. 2026-10-21
# (AINF-433): a server started with the user manager hit the always-connected
# phone before that ACL existed, android-tools 35.0.2 segfaulted on "insufficient
# permissions", and the 5-s restarts then died on "smartsocket listener: Address
# already in use". Hence the group rule below (works without a seat) and the
# server bound to the graphical session.
#
# Phone side, one-time and persistent across phone reboots:
#   - Developer options -> USB debugging: ON
#   - Developer options -> Default USB configuration: "File transfer"
#     (the per-connection "charging only" default hides the adb interface)
#   - On the RSA prompt, tick "Always allow from this computer" — the host key
#     is ~/.android/adbkey here and is stored in /data/misc/adb/adb_keys there.

{ pkgs, ... }:

{
  # adb/fastboot in environment.systemPackages. programs.adb was removed in NixOS 26.05 (it only added this package once udev moved to systemd's uaccess rules — see above).
  environment.systemPackages = [ pkgs.android-tools ];

  # Keep an adb server running so a phone is picked up automatically on plug-in
  # and after a reboot of either side, without anyone having to run a command
  # first. adb hotplug-detects devices while the server is up.
  systemd.user.services.adb-server = {
    description = "Android Debug Bridge server";
    wantedBy = [ "graphical-session.target" ];
    after = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    unitConfig = {
      StartLimitIntervalSec = 120;
      StartLimitBurst = 4;
    };
    serviceConfig = {
      # nodaemon keeps it in the foreground so systemd tracks the real process.
      # No `-a`: the server stays bound to 127.0.0.1:5037 rather than every
      # interface. Adding it would expose full device control to the LAN.
      ExecStart = "${pkgs.android-tools}/bin/adb server nodaemon";
      Restart = "always";
      # > the time the kernel holds 127.0.0.1:5037 after a crash.
      RestartSec = 15;
    };
  };

  services.udev.extraRules = ''
    SUBSYSTEM=="usb", ENV{ID_USB_INTERFACES}=="*:ff4201:*", MODE="0660", GROUP="users"
  '';
}
