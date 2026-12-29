{ pkgs, systemSettings, ... }:
{
  boot.kernelPackages = pkgs.linuxPackages_latest;
  hardware.amdgpu.overdrive.enable = systemSettings.amdLACTdriverEnable;
}
