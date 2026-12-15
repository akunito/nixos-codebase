{ pkgs, ... }:

# Plasma test tooling for developing desktop changes in place (Diego's ask 2026-11-30, AINF-610 follow-up):
# plasmoidviewer/plasmawindowed (plasma-sdk), kdotool (KWin window scripting), imagemagick (screenshot crops),
# ydotool (virtual pointer/keys; needs a root ydotoold on a socket, started per test, no permanent daemon).
{
  home.packages = [ pkgs.kdePackages.plasma-sdk pkgs.kdotool pkgs.imagemagick pkgs.ydotool ];
}
