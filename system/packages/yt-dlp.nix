{
  lib,
  pkgs,
  pkgs-unstable,
  systemSettings,
  ...
}:
{
  config = lib.mkIf (systemSettings.ytDlpEnable or true) {
    environment.systemPackages = [ pkgs.yt-dlp ];
  };
}
