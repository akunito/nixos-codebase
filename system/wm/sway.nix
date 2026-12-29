{
  pkgs,
  lib,
  userSettings,
  systemSettings,
  config,
  ...
}:

let
  swayEnabled = userSettings.wm == "sway" || systemSettings.swayBesidePlasmaEnable == true;
in
{
  imports = [
    ./wayland.nix
    ./pipewire.nix
    ./fonts.nix
    ./dbus.nix
    ../dm/sddm.nix
    ../dm/greetd.nix
    ./keyd.nix
  ];

  programs.sway = lib.mkIf swayEnabled {
    enable = true;
    package = if (systemSettings.swayUseSwayfx or true) then pkgs.swayfx else pkgs.sway;
    extraPackages = with pkgs; [
      swaylock-effects
      swayidle
      xwayland
    ];
  };

  services.displayManager.sddm = lib.mkIf (swayEnabled && !(systemSettings.greetdEnable or false)) (lib.mkMerge [
    {
      enable = true;
      wayland.enable = false;
    }
    (lib.mkIf (!(systemSettings.sddmBreezePatchedTheme or false)) {
      theme = "sddm-astronaut-theme";
      extraPackages = [
        pkgs.sddm-astronaut
        pkgs.kdePackages.qtmultimedia
      ];
    })
    (lib.mkIf (systemSettings.sddmBreezePatchedTheme or false) {
      settings = {
        Theme = {
          Current = "breeze-patched";
        };
      };
    })
    (lib.mkIf ((systemSettings.sddmSetupScript or null) != null) {
      setupScript = systemSettings.sddmSetupScript;
    })
  ]);

  services.displayManager.defaultSession = lib.mkIf swayEnabled "sway";

  environment.systemPackages = lib.mkIf swayEnabled (
    if (systemSettings.sddmBreezePatchedTheme or false)
    then [
      (import ../dm/sddm-breeze-patched-theme.nix { inherit pkgs; })
    ]
    else if !(systemSettings.greetdEnable or false)
    then [
      pkgs.sddm-astronaut
    ]
    else []
  );

  environment.variables = lib.mkMerge [
    (lib.mkIf swayEnabled {
      NIXOS_OZONE_WL = "1";
    })
    (lib.mkIf (swayEnabled && systemSettings.gpuType == "amd") {
      VK_ICD_FILENAMES = "/run/opengl-driver/share/vulkan/icd.d/radeon_icd.x86_64.json:/run/opengl-driver-32/share/vulkan/icd.d/radeon_icd.i686.json";
      AMD_VULKAN_ICD = "RADV";
    })
  ];

  security.polkit.enable = lib.mkIf swayEnabled true;

  systemd.user.services.polkit-gnome-authentication-agent-1 = lib.mkIf swayEnabled {
    description = "polkit-gnome-authentication-agent-1";
    wantedBy = [ "graphical-session.target" ];
    after = [ "graphical-session.target" ];
    serviceConfig = {
      Type = "simple";
      ExecStart = "${pkgs.polkit_gnome}/libexec/polkit-gnome-authentication-agent-1";
      Restart = "on-failure";
      RestartSec = 1;
      TimeoutStopSec = 10;
    };
  };

  programs.xwayland.enable = lib.mkIf swayEnabled true;

  security.pam.services = lib.mkIf swayEnabled {
    swaylock.enableKwallet = true;
  };

  services.xserver = lib.mkIf swayEnabled {
    enable = true;
    excludePackages = lib.optionals (userSettings.wm == "sway") (with pkgs; [ xrandr xsetroot xinput xlsclients xprop ])
      ++ lib.optional (!userSettings.duplicateAppsEnable) pkgs.xterm;
  };
}
