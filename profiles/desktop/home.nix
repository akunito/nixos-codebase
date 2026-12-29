{ config, lib, systemSettings, userSettings, ... }:
{
  imports = [
    ../../user/wm/sway/sway.nix
    ../../user/shell/cli-collection.nix
    ../../user/app/git/git.nix
    ../../user/app/file-manager/file-manager.nix
  ]
  ++ lib.optional systemSettings.stylixEnable ../../user/style/stylix.nix
  ++ lib.optional userSettings.flatpakEnable ../../user/app/flatpak/flatpak.nix
  ++ lib.optional userSettings.yaziEnable ../../user/app/yazi/yazi.nix
  ++ lib.optional userSettings.zenBrowserEnable ../../user/app/browser/zen.nix;

  home.username = userSettings.username;
  home.homeDirectory = "/home/${userSettings.username}";
  home.stateVersion = userSettings.homeStateVersion;
  home.packages = userSettings.homePackages;
  programs.home-manager.enable = true;

  xdg.enable = true;
  xdg.userDirs = { enable = true; createDirectories = true; };
  home.sessionVariables = {
    EDITOR = userSettings.editor;
    SPAWNEDITOR = userSettings.spawnEditor;
  } // lib.optionalAttrs userSettings.zenIsDefaultBrowser { BROWSER = "zen-beta"; };
}
