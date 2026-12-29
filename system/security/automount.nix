{ lib, ... }:

{
  services.devmon.enable = true;
  systemd.user.services.devmon.unitConfig.ConditionUser = lib.mkForce "!@system";
  services.gvfs.enable = true;
  services.udisks2.enable = true;
}
