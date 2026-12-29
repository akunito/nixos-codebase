{ lib, systemSettings, userSettings, ... }:

let
  renames = systemSettings.audioDeviceRenames or { };

  rt = systemSettings.pipewireRealtimeEnable or false;
  rtArgs = {
    "module.rt.args" = {
      "rtportal.enabled" = false;
      "rt.time.soft" = 200000;
      "rt.time.hard" = 200000;
    };
  };
in
{
  security.rtkit.enable = true;
  users.users.${userSettings.username}.extraGroups = lib.mkIf rt [ "pipewire" ];
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    jack.enable = systemSettings.pipewireJackEnable or false;

    extraConfig.pipewire."99-no-x11-bell" = lib.mkIf (systemSettings.pipewireX11BellDisable or false) {
      "context.properties"."module.x11.bell" = false;
    };

    extraConfig.pipewire."98-rt-no-portal" = lib.mkIf rt rtArgs;
    extraConfig.pipewire-pulse."98-rt-no-portal" = lib.mkIf rt rtArgs;
    extraConfig.client."98-rt-no-portal" = lib.mkIf rt rtArgs;

    wireplumber.extraConfig = lib.optionalAttrs rt { "98-rt-no-portal" = rtArgs; } // lib.optionalAttrs (renames != { }) {
      "51-audio-device-names" = {
        "monitor.alsa.rules" = lib.mapAttrsToList (card: friendly: {
          matches = [ { "api.alsa.card.name" = card; } ];
          actions.update-props = {
            "device.description" = friendly;
            "device.nick" = friendly;
            "node.description" = friendly;
            "node.nick" = friendly;
          };
        }) renames;
      };
    };
  };
}
