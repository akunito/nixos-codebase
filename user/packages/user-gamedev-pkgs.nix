{
  config,
  lib,
  pkgs,
  pkgs-stable,
  pkgs-unstable,
  userSettings,
  systemSettings,
  ...
}:
{
  config = lib.mkIf (userSettings.userGamedevPkgsEnable or false) {
    home.packages = [
      # === Game Development ===
      pkgs-stable.godot_4 # Godot 4.5.x (the game project targets 4.5); unstable 4.7.2 fails to build since 2026-10-20 (needs harfbuzz-vector .pc)
    ];
  };
}
