{ systemSettings, lib, ... }:


lib.mkIf (systemSettings.fwupdEnable or false) {
  services.fwupd.enable = true;
}
