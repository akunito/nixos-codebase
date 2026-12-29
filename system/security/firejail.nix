{ pkgs, lib, systemSettings, ... }:

lib.mkIf (systemSettings.firejailEnable or true) {
  environment.systemPackages = with pkgs; [ firejail ];
  programs.firejail.enable = true;
  programs.firejail.wrappedBinaries = {
  };
}
