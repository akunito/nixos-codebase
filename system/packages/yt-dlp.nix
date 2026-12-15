{
  lib,
  pkgs,
  pkgs-unstable,
  systemSettings,
  ...
}:
{
  # Imported for every NixOS profile by lib/flake-base.nix. Unstable on purpose:
  # YouTube breaks extractors often and stable's yt-dlp lags behind the fixes.
  config = lib.mkIf (systemSettings.ytDlpEnable or true) {
    # TEMPORARY (2026-11-04, AINF-533): stable while pkgs-unstable carries brotli 1.2.0 (CVE-2026-111497,
    # CISA KEV, decoder overflow; python brotli → yt-dlp). Same yt-dlp version on both (2026.10.21).
    # Back to pkgs-unstable once `nix eval …pkgs-unstable.brotli.version` is >= 1.2.1.
    environment.systemPackages = [ pkgs.yt-dlp ];
  };
}
