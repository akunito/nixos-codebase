{ config, lib, ... }:

{
  security.pam.services = lib.mkIf config.services.displayManager.sddm.enable {
    login.enableKwallet = true;
    sddm.enableKwallet = true;
  };

  services.displayManager.sddm.settings = lib.mkIf config.services.displayManager.sddm.enable {
    General = {
      Numlock = "on";
    };
  };
}

