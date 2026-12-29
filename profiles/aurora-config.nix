# A sample desktop: what differs from lib/defaults.nix. The machine is invented.
{
  systemSettings = {
    hostname = "aurora";
    envProfile = "aurora";
    systemStable = true;
    gpuType = "amd";
    amdLACTdriverEnable = true;
    enableDesktopPerformance = true;

    stylixEnable = true;
    swwwEnable = true;
    swayPrimaryMonitor = "DP-1";
    swaysomeNativeGroups = true;
    swayWorkspaceOutputPins = [
      { criteria = "DP-1"; group = 1; }
      { criteria = "DP-2"; group = 2; }
    ];
    swayUseSwayfx = false;
    swayXwaylandZeroScaling = true;
    swayAboveFullscreen = true;
    swayWindowStacking = true;
    swayFloatingDriftFix = true;
    swayncMovableEnable = true;
    swayncOutputSwitchEnable = true;
    nwgDisplaysEnable = true;
    btAudioAutoDefaultEnable = true;

    gamemodeEnable = true;
    xboxControllerEnable = true;
    kernelRareNetProtoBlacklist = true;

    zramSwapEnable = true;
  };

  userSettings = {
    username = "user";
    name = "User";
    theme = "ashes";
    zenBrowserEnable = true;
    zenIsDefaultBrowser = true;
    yaziEnable = true;
    dolphinTunedEnable = true;
  };
}
