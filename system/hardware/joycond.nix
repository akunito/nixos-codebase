{ config, pkgs, lib, systemSettings, ... }:

{
  services.joycond.enable = true;

  boot.kernelModules = [ "hid_nintendo" ];
}
