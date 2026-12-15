{
  config,
  lib,
  pkgs,
  pkgs-unstable,
  userSettings,
  systemSettings,
  ...
}:
{
  config = lib.mkIf (userSettings.userAiPkgsEnable or false) {
    home.packages = [
      # === AI & Machine Learning ===
      pkgs-unstable.ollama
      pkgs-unstable.openai-whisper
      # 2026-10-21 AINF-446: lmstudio removed (0 launches; 2.3 GB re-extract per bump).
    ];
  };
}
