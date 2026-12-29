{ pkgs, lib, systemSettings, userSettings, ... }:
{
  imports = [
    ../../system/hardware-configuration.nix
    ../../system/hardware/kernel.nix
    ../../system/hardware/systemd.nix
    ../../system/hardware/power.nix
    ../../system/hardware/time.nix
    ../../system/hardware/opengl.nix
    ../../system/hardware/gpu-monitoring.nix
    ../../system/hardware/bluetooth.nix
    ../../system/hardware/performance.nix
    ../../system/hardware/io-scheduler.nix
    ../../system/shell/env-profile.nix
    ../../system/packages/system-basic-tools.nix
    ../../system/packages/system-network-tools.nix
    ../../system/packages/yt-dlp.nix
    ../../system/security/automount.nix
    ../../system/security/firejail.nix
    ../../system/security/firewall.nix
    ../../system/security/polkit.nix
    ../../system/wm/sway.nix
    ../../system/app/portals.nix
    ../../system/app/gamemode.nix
    ../../system/app/steam.nix
  ]
  ++ lib.optional systemSettings.stylixEnable ../../system/style/stylix.nix
  ++ lib.optional userSettings.flatpakEnable ../../system/app/flatpak.nix
  ++ lib.optional systemSettings.xboxControllerEnable ../../system/hardware/xbox.nix
  ++ lib.optional systemSettings.joycondEnable ../../system/hardware/joycond.nix
  ++ lib.optional systemSettings.appImageEnable ../../system/app/appimage.nix
  ++ lib.optional systemSettings.zramSwapEnable ../../system/hardware/zram.nix
  ++ lib.optional systemSettings.zswapEnable ../../system/hardware/zswap.nix
  ++ lib.optional systemSettings.nixLdEnable ../../system/app/nix-ld.nix
  ++ lib.optional systemSettings.fluorineEnable ../../system/app/fluorine-nix-ld.nix
  ++ lib.optional systemSettings.fwupdEnable ../../system/hardware/fwupd.nix
  ++ lib.optional systemSettings.kernelRareNetProtoBlacklist ../../system/security/rare-net-protocols.nix
  ++ lib.optional systemSettings.nixExtraCachesEnable ../../system/app/nix-extra-caches.nix;

  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  nix.gc = { automatic = true; dates = "weekly"; options = "--delete-older-than 30d"; };
  nix.optimise.automatic = true;

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.efi.efiSysMountPoint = systemSettings.bootMountPath;
  boot.loader.timeout = systemSettings.bootLoaderTimeout;

  networking.hostName = systemSettings.hostname;
  networking.extraHosts = systemSettings.extraHosts;
  networking.networkmanager.enable = systemSettings.networkManager;

  time.timeZone = systemSettings.timezone;
  i18n.defaultLocale = systemSettings.locale;
  i18n.extraLocaleSettings.LC_TIME = systemSettings.timeLocale;

  users.users.${userSettings.username} = {
    isNormalUser = true;
    uid = 1000;
    description = userSettings.name;
    extraGroups = userSettings.extraGroups;
  };
  users.defaultUserShell = pkgs.zsh;
  programs.zsh.enable = true;
  fonts.fontDir.enable = true;

  environment.systemPackages = systemSettings.systemPackages;
  system.stateVersion = systemSettings.systemStateVersion;
}
