{
  config,
  lib,
  pkgs,
  pkgs-unstable,
  pkgs-stable,
  systemSettings,
  ...
}:
{
  config = lib.mkIf (systemSettings.systemBasicToolsEnable or true) {
    environment.systemPackages = with pkgs; [
      vim
      wget

      zsh

      home-manager

      rsync


      dialog
      gparted
      lm_sensors
      smartmontools

      openssl
      python3
      qt5.qtbase


    ]
    ++ lib.optional (systemSettings.sunshineEnable or false) pkgs.sunshine;
  };
}
