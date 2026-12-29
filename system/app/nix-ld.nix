
{ config, lib, pkgs, systemSettings, ... }:

lib.mkIf (systemSettings.nixLdEnable or false) {
  programs.nix-ld.enable = true;
  programs.nix-ld.libraries =
    (with pkgs; [
      stdenv.cc.cc.lib
      zlib
      openssl
      curl
      glib
      libgcc
    ])
    ++ (systemSettings.nixLdExtraLibraries or [ ]);
}
