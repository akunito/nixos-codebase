{
  pkgs,
  pkgs-unstable,
  systemSettings,
  lib,
  ...
}:

{
  hardware.graphics = {
    enable = true;
    enable32Bit = true;
  };

  hardware.graphics.extraPackages = lib.mkIf (systemSettings.gpuType == "amd") (with pkgs; [
    rocmPackages.clr.icd
    libva
    libva-vdpau-driver
    libvdpau-va-gl
  ]);

  hardware.graphics.extraPackages32 = with pkgs; [
  ];

  environment.systemPackages =
    with pkgs;
    lib.mkIf (systemSettings.amdLACTdriverEnable == true) [ lact ];
  systemd.packages = with pkgs; lib.mkIf (systemSettings.amdLACTdriverEnable == true) [ lact ];
  systemd.services.lactd = lib.mkIf (systemSettings.amdLACTdriverEnable == true) {
    wantedBy = [ "multi-user.target" ];
  };

}
