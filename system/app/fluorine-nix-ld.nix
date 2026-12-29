
{ lib, pkgs, systemSettings, ... }:

lib.mkIf (systemSettings.fluorineEnable or false) {
  programs.nix-ld.enable = true;
  programs.nix-ld.libraries = with pkgs; [
    libGL libglvnd libx11 libxkbcommon fontconfig stdenv.cc.cc.lib nss nspr wayland libxcb libgbm expat
    libdrm libxcb-util libxcb-image libxcb-keysyms libxcb-render-util libxcb-wm
  ];
}
