{ lib, ... }:

{
  services.devmon.enable = true; # service, which monitors device events and provides a way to react to them.
  # devmon is a user unit (WantedBy=default.target), so the sddm greeter's user manager (uid 175)
  # started a second copy: "multiple instances of devmon appear to be running" (AINF-442, 2026-10-22).
  systemd.user.services.devmon.unitConfig.ConditionUser = lib.mkForce "!@system";
  services.gvfs.enable = true; # service, which provides a virtual file system layer for accessing remote and network file systems.
  services.udisks2.enable = true; # service, which provides a daemon for handling removable media and disk drives.
}
