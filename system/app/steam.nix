{ pkgs, userSettings, lib, ... }:

{
  programs.steam = lib.mkIf userSettings.steamPackEnable {
    enable = true;
    protontricks.enable = true;
    gamescopeSession.enable = false;
    extraPackages = [ pkgs.gamescope pkgs.mangohud ] ++ lib.optional userSettings.vkbasaltEnable pkgs.vkbasalt;
  };
}
