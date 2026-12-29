{ pkgs, ... }:

{
  home.packages = [ pkgs.kdePackages.dolphin ];

  xdg.mime.enable = true;
  xdg.mimeApps.enable = true;
  xdg.mimeApps.defaultApplications."inode/directory" = "org.kde.dolphin.desktop";
}
