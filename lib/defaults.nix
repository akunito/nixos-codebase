
{
  systemSettings = {
    system = "x86_64-linux";

    timezone = "UTC";
    locale = "en_US.UTF-8";
    timeLocale = "en_US.UTF-8";
    bootMountPath = "/boot";

    gpuType = "intel";

    polkitRules = "";

    firejailEnable = true;

    networkManager = true;

    btAudioAutoDefaultEnable = false;
    btAudioFallbackSink = "";
    btAudioFallbackSource = "";

    extraHosts = "";

    journaldMaxUse = "100M";
    journaldMaxRetentionSec = "14day";
    journaldCompress = true;
    journaldKeepFree = null;
    journaldMaxFileSec = null;
    coredumpMaxUse = null;
    coredumpStorageNone = false;

    allowedTCPPorts = [ ];
    allowedUDPPorts = [ ];
    firewallInterfaces = { };
    firewallLogRefusedEnable = false;

    firewallReversePathLoose = false;

    iwlwifiDisablePowerSave = false;
    TLP_ENABLE = false;
    PROFILE_ON_BAT = "low-power";
    PROFILE_ON_AC = "performance";
    WIFI_PWR_ON_AC = "off";
    WIFI_PWR_ON_BAT = "on";
    USB_AUTOSUSPEND = 1;
    START_CHARGE_THRESH_BAT0 = 95;
    STOP_CHARGE_THRESH_BAT0 = 100;
    CPU_ENERGY_PERF_POLICY_ON_AC = "performance";
    CPU_ENERGY_PERF_POLICY_ON_BAT = "power";
    CPU_SCALING_GOVERNOR_ON_AC = "performance";
    CPU_SCALING_GOVERNOR_ON_BAT = "powersave";

    INTEL_GPU_MIN_FREQ_ON_AC = 300;
    INTEL_GPU_MIN_FREQ_ON_BAT = 300;
    LOGIND_ENABLE = true;
    lidSwitch = "suspend";
    lidSwitchExternalPower = "suspend";
    lidSwitchDocked = "ignore";
    powerKey = "poweroff";
    MEM_SLEEP_ON_AC = "deep";
    MEM_SLEEP_ON_BAT = "deep";
    powerManagement_ENABLE = false;
    power-profiles-daemon_ENABLE = false;

    enableDesktopPerformance = false;
    enableLaptopPerformance = false;

    gamemodeEnable = false;
    fluorineEnable = false;
    kernelRareNetProtoBlacklist = false;
    sunshineEnable = false;
    sunshineAutoStart = false;
    stylixEnable = false;
    xboxControllerEnable = false;
    joycondEnable = false;
    appImageEnable = false;
    nixLdEnable = false;
    nixLdExtraLibraries = [ ];
    swwwEnable = false;
    swayncCriticalStyleEnable = false;
    swayncOutputSwitchEnable = false;
    swayncDefaultOutput = null;
    swayncMovableEnable = false;
    libinputGesturesEnable = false;
    swayPrimaryMonitor = null;

    fwupdEnable = false;

    amdLACTdriverEnable = false;

    greetdEnable = false;
    sddmBreezePatchedTheme = false;
    sddmSetupScript = null;

    atuinAutoSync = false;

    bootLoaderTimeout = 2;

    systemBasicToolsEnable = true;
    systemNetworkToolsEnable = false;
    ytDlpEnable = true;

    nixDaemonBackgroundEnable = false;
    nixDaemonMemoryHigh = "45%";
    nixDaemonMemoryMax = "65%";
    nixDaemonCpuIdle = false;
    nixBuildReserveMin = 4;
    nixBuildReservePercent = 25;
    nixBuildMaxCoresPerJob = 4;
    nixExtraCachesEnable = false;

    zramSwapEnable = false;
    desktopMemoryMinMB = null;
    desktopDirtyMB = null;
    browserMemoryMinMB = 0;
    zramSwapMemoryPercent = 25;
    zswapEnable = false;

    swayWorkspaceOutputPins = [ ];

    swayKeyboardLayouts = [
      "us"
    ];

    swayIdleLockTimeout = 300;
    swayIdleMonitorOffTimeout = 600;
    swayIdleSuspendTimeout = 1800;
    swayIdleDisableMonitorPowerOff = false;

    audioDeviceRenames = { };

    bluetoothDisableUsbAutosuspend = false;
    bluetoothBlockDuringSleep = false;

    pipewireX11BellDisable = false;
    pipewireRealtimeEnable = false;
    pipewireJackEnable = false;

    bluetoothPowerOnBoot = true;

    swayUseSwayfx = true;
    swayBesidePlasmaEnable = false;

    swayXwaylandZeroScaling = false;
    swayXwaylandDpi = 96;
    swayAboveFullscreen = false;
    swayWindowStacking = false;
    swayFloatingDriftFix = false;

    nwgDisplaysEnable = false;
    swaysomeNativeGroups = false;

    fonts = [ ];

    envProfile = "unknown";

    systemStateVersion = "24.11";
    systemStable = false;

    systemPackages = [ ];
  };

  userSettings = {
    extraGroups = [
      "networkmanager"
      "wheel"
    ];

    theme = "miramare";
    wm = "sway";
    wmType = "wayland";

    steamPackEnable = false;
    vkbasaltEnable = false;

    flatpakEnable = true;
    yaziEnable = false;

    starshipEnable = true;
    starshipHostStyle = "bold white";

    gitUser = "user";
    gitEmail = "user@example.com";

    zenBrowserEnable = false;
    zenProfileDir = "default";
    zenIsDefaultBrowser = false;
    zenSineEnable = false;
    zenFoldersOwnedTabs = false;
    zenExternalLinksInTabs = false;
    term = "kitty";
    font = "Intel One Mono";
    editor = "nano";
    qtPortalFileDialogEnable = false;
    dolphinTunedEnable = false;
    duplicateAppsEnable = false;

    homePackages = [ ];

    zshinitContent = ''
      bindkey '\e[1~' beginning-of-line
      bindkey '\e[4~' end-of-line
      bindkey '\e[3~' delete-char

      insert-newline() {
        LBUFFER="$LBUFFER"$'\n'
      }
      zle -N insert-newline

      bindkey '^[[13;2u' insert-newline
      bindkey '^[[27;2;13~' insert-newline
      bindkey '^[OM' insert-newline

      if [[ -n "$TMUX" ]]; then
        bindkey '^[[13;2u' insert-newline
      fi

      PROMPT=" ◉ %U%F{magenta}%n%f%u@%U%F{magenta}%m%f%u:%F{yellow}%~%f
      %F{green}→%f "
      RPROMPT="%F{red}▂%f%F{yellow}▄%f%F{green}▆%f%F{cyan}█%f%F{blue}▆%f%F{magenta}▄%f%F{white}▂%f"
      [ $TERM = "dumb" ] && unsetopt zle && PS1='$ '
    '';

    homeStateVersion = "24.11";

    spawnEditor = "exec kitty -e nano";
  };
}
