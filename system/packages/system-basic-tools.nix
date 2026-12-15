{
  config,
  lib,
  pkgs,
  pkgs-unstable,
  pkgs-stable,
  systemSettings,
  ...
}:
{
  config = lib.mkIf (systemSettings.systemBasicToolsEnable or true) {
    environment.systemPackages = with pkgs; [
      # === Basic CLI Tools ===
      vim
      wget

      # === Shell ===
      zsh

      # === System Management ===
      home-manager
      cryptsetup

      # === Backup & Sync ===
      rsync
      nfs-utils
      restic

      # === VPN ===
      pkgs-unstable.wireguard-tools

      # === System Utilities ===
      dialog
      gparted
      lm_sensors
      smartmontools
      sshfs

      # === Libraries & Dependencies ===
      openssl
      python3
      qt5.qtbase

      # === Printing ===
      cups-filters

      # === Security ===
      gitleaks
    ]
    # stable like the sway unit's ExecStart; unstable's qtbase pulled brotli 1.2.0 (CVE-2026-111497, KEV), 2026-11-04
    ++ lib.optional (systemSettings.sunshineEnable or false) pkgs.sunshine;
  };
}
