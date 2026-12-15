# LAPTOP Base Configuration
# Shared settings for all laptop profiles (LAPTOP, YOGAAKU, etc.)
# Profile-specific configs import this and override as needed.
# Defaults are in lib/defaults.nix

{
  systemSettings = {
    nixDaemonBackgroundEnable = true; # AINF-527: nix-daemon below the desktop (CPUWeight 10, IO idle, RAM %, threads from nproc)
    maintenanceResumeGuardEnable = true; # AINF-548: nix-gc/optimise/docker reapers/claude backup wait 8-18 min after resume/boot + low io PSI (tested on X13 2026-11-16)
    # Performance profile for laptops
    enableLaptopPerformance = true;

    # Shell features
    atuinAutoSync = true; # Enable Atuin cloud sync for shell history

    # Sway/SwayFX integration (same flag as DESK - no renaming)
    enableSwayForDESK = true;

    # Theming
    stylixEnable = true;
    swwwEnable = true;
    waypaperEnable = true; # Enable Waypaper GUI wallpaper manager (Hyper+Shift+S)

    # Trayscale GUI for manual Tailscale control (Sway tray app)
    trayscaleGuiEnable = true;

    # === Monitor Management (Imperative GUI) ===
    nwgDisplaysEnable = true; # Visual monitor layout GUI (Hyper+Shift+D)
    kanshiImperativeMode = true; # User-managed kanshi config for laptops (more flexibility)
    swaysomeNativeGroups = true; # Focus-immune per-monitor workspace groups (swaysome init+rearrange; drops focus-fragile assign-groups.sh that breaks under focus_follows_mouse on hotplug)

    # Power management - TLP handles everything for laptops
    powerManagement_ENABLE = false;
    power-profiles-daemon_ENABLE = false;
    TLP_ENABLE = true;

    # Battery thresholds (Health preservation - common defaults)
    START_CHARGE_THRESH_BAT0 = 75;
    STOP_CHARGE_THRESH_BAT0 = 80;

    # Laptop-specific power savings
    wifiPowerSave = true;

    # Polkit - common rules for laptop users
    polkitEnable = true;
    polkitRules = ''
      polkit.addRule(function(action, subject) {
        if (
          subject.isInGroup("users") && (
            // Allow reboot and power-off actions
            action.id == "org.freedesktop.login1.reboot" ||
            action.id == "org.freedesktop.login1.reboot-multiple-sessions" ||
            action.id == "org.freedesktop.login1.power-off" ||
            action.id == "org.freedesktop.login1.power-off-multiple-sessions" ||
            action.id == "org.freedesktop.login1.suspend" ||
            action.id == "org.freedesktop.login1.suspend-multiple-sessions" ||
            action.id == "org.freedesktop.login1.logout" ||
            action.id == "org.freedesktop.login1.logout-multiple-sessions" ||

            // Allow managing specific systemd units
            (action.id == "org.freedesktop.systemd1.manage-units" &&
              action.lookup("verb") == "start" &&
              action.lookup("unit") == "mnt-NFS_Backups.mount")

            // REMOVED 2026-12-01 (AINF-609 F1, same fix as DESK-config ec576087): passwordless
            // policykit.exec for rsync/restic. Both run as root with arbitrary paths, so every member of
            // "users" had silent root (measured on DESK_A: pkcheck polkit.result=yes for aga). Backups use
            // the security.wrappers.restic capability binary, never pkexec.
          )
        ) {
          return polkit.Result.YES;
        }
      });
    '';

    # Smart lid behavior: suspend if no ext monitor, disable display if docked
    swaySmartLidEnable = true;

    # Laptop mode for timers (AINF-481, 2026-10-23): a laptop is rarely up at the OnCalendar
    # minute, and Persistent catch-ups fire at resume before the network is back. These make
    # home_backup / autoSystemUpdate also run 15-20 min after boot, at resume and every hour or
    # two of uptime, while a success stamp keeps it to one landed run per 20 h / 6 days (the
    # update additionally waits for AC). Inert on a profile that does not enable the service.
    homeBackupRetryEvery = "1h";
    homeBackupMinIntervalHours = 20;
    homeBackupAgeMetricEnable = true; # AINF-631: export the stamp (X13, LAPTOP_A/YOGA, DESK_A incl. its akunito job); inert without homeBackupEnable
    autoSystemUpdateRetryEvery = "2h";
    autoSystemUpdateMinIntervalHours = 144;
    # autoSystemDeploy laptop mode (AINF-505/506): retry while up and on AC, deploy only when the lock moved
    # or the last deploy is > 6 days old. Inert unless the profile sets autoSystemDeployEnable.
    autoSystemDeployRetryEvery = "3h";

    # Lid closed 60 s at the SDDM login screen → suspend. logind lid=ignore on every laptop (Sway's
    # bindswitch / PowerDevil own the lid, both only inside a session), so nothing handled it there.
    greeterLidSuspendEnable = true;

    # Power button suspends (laptops only — DESK keeps "ignore" from defaults.nix)
    powerKey = "suspend";

    # Power-aware idle: shorter timeouts on battery, normal on AC
    swayIdlePowerAwareEnable = true;

    # Hibernation: auto-hibernate after 10 min suspend on battery.
    # ONLY takes effect on machines that also set hibernateSwapLuksUUID
    # (per-machine, after creating the LUKS swap — see hibernate.nix).
    # Without the UUID, idle/lid scripts fall back to plain suspend.
    hibernateEnable = true;

    # Laptop power tuning: idle power reduction
    laptopPowerTuningEnable = true;

    # Bluetooth: start radio off (saves ~0.3 W, enable via blueman when needed)
    bluetoothPowerOnBoot = false;

    # SwayFX: disable blur/shadows on battery (saves GPU power)
    swayBatteryReduceEffects = true;

    # Common laptop features
    wireguardEnable = true;
    appImageEnable = true;
    nextcloudEnable = true;

    systemStable = false;
  };

  userSettings = {
    extraGroups = [
      "networkmanager"
      "wheel"
      "input"
      "dialout"
    ];

    theme = "ashes";
    wm = "plasma6";

    browser = "vivaldi";
    spawnBrowser = "vivaldi";
    defaultRoamDir = "Personal.p";
    term = "kitty";
    font = "Intel One Mono";

    fileManager = "dolphin";

    gitUser = "akunito";
    gitEmail = "owner@example.com";

    # === Shell Customization ===
    starshipHostStyle = "bold green"; # Green for LAPTOP profiles

    zshinitContent = ''
      # Keybindings for Home/End/Delete keys
      bindkey '\e[1~' beginning-of-line     # Home key
      bindkey '\e[4~' end-of-line           # End key
      bindkey '\e[3~' delete-char           # Delete key

      PROMPT=" ◉ %U%F{magenta}%n%f%u@%U%F{blue}%m%f%u:%F{yellow}%~%f
      %F{green}→%f "
      RPROMPT="%F{red}▂%f%F{yellow}▄%f%F{green}▆%f%F{cyan}█%f%F{blue}▆%f%F{magenta}▄%f%F{white}▂%f"
      [ $TERM = "dumb" ] && unsetopt zle && PS1='$ '
    '';

    sshExtraConfig = ''
      # sshd.nix -> programs.ssh.extraConfig
      Host github.com
        HostName github.com
        User akunito
        IdentityFile ~/.ssh/id_ed25519 # Generate this key for github if needed
        AddKeysToAgent yes

      # VPS (SSH via Tailscale or WireGuard — VPN-only, non-standard port)
      Host vps vps-prod 100.64.0.6 172.26.5.155
        Port 56777
        ForwardAgent yes
    '';
  };
}
