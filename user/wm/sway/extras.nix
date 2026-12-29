{
  config,
  pkgs,
  pkgs-unstable,
  lib,
  userSettings,
  systemSettings,
  ...
}:

let
  swayPkg = if (systemSettings.swayUseSwayfx or true) then pkgs.swayfx else pkgs.sway;
in
{
  xdg.configFile."libinput-gestures.conf".text = ''

    gesture swipe left 3 ${swayPkg}/bin/swaymsg workspace next_on_output
    gesture swipe right 3 ${swayPkg}/bin/swaymsg workspace prev_on_output
  '';

  xdg.configFile."swappy/config".text =
    let
      stylixAvailable =
        systemSettings.stylixEnable == true
        && (config ? stylix)
        && (config.stylix ? fonts)
        && (config ? lib)
        && (config.lib ? stylix)
        && (config.lib.stylix ? colors);

      hexToRgbaSolid =
        hex:
        let
          part = at: toString (lib.fromHexString (builtins.substring at 2 hex));
        in
        "rgba(${part 0}, ${part 2}, ${part 4}, 1)";

      saveDir = "${config.home.homeDirectory}/Pictures/Screenshots";
      fontName =
        if stylixAvailable then config.stylix.fonts.sansSerif.name else "JetBrainsMono Nerd Font";
      accentHex = if stylixAvailable then config.lib.stylix.colors.base0D else "268bd2";
    in
    lib.generators.toINI { } {
      Default = {
        save_dir = saveDir;
        save_filename_format = "swappy-%Y%m%d-%H%M%S.png";
        show_panel = false;
        line_size = 5;
        text_size = 20;
        text_font = fontName;
        custom_color = hexToRgbaSolid accentHex;
      };
    };

  home.activation.ensureScreenshotsDir = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    mkdir -p "$HOME/Pictures/Screenshots" || true
  '';

  home.file.".config/sway/scripts/screenshot.sh" = {
    source = ./scripts/screenshot.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/app-toggle.sh" = {
    source = ./scripts/app-toggle.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/waybar-toggle.sh" = {
    source = ./scripts/waybar-toggle.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/window-move.sh" = {
    source = ./scripts/window-move.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/window-overview-grouped.sh" = {
    source = ./scripts/window-overview-grouped.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/rofi-power-mode.sh" = {
    source = ./scripts/rofi-power-mode.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/graceful-quit.sh" = {
    source = ./scripts/graceful-quit.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/waybar-metrics.sh" = {
    source = ./scripts/waybar-metrics.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/waybar-mic.sh" = {
    source = ./scripts/waybar-mic.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/waybar-gpu-tool.sh" = {
    source = ./scripts/waybar-gpu-tool.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/waybar-notifications.sh" = {
    source = ./scripts/waybar-notifications.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/idle-inhibit.sh" = {
    source = ./scripts/idle-inhibit.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/mic-toggle.sh" = {
    source = ./scripts/mic-toggle.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/swaysome-groups-setup.sh" = {
    source = ./scripts/swaysome-groups-setup.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/swaysome-groups-startup.sh" = {
    source = ./scripts/swaysome-groups-startup.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/workspace-utils.sh" = {
    source = ./scripts/workspace-utils.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/workspace-nav-prev.sh" = {
    source = ./scripts/workspace-nav-prev.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/workspace-nav-next.sh" = {
    source = ./scripts/workspace-nav-next.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/workspace-move-prev.sh" = {
    source = ./scripts/workspace-move-prev.sh;
    executable = true;
  };

  home.file.".config/sway/scripts/workspace-move-next.sh" = {
    source = ./scripts/workspace-move-next.sh;
    executable = true;
  };

  home.packages = with pkgs; [
    swayPkg
    swaylock-effects
    swayidle
    (writeShellScriptBin "idle-inhibit" ''exec ${bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/idle-inhibit.sh "$@"'')
    (writeShellScriptBin "mic-toggle" ''exec ${bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/mic-toggle.sh "$@"'')
    swaynotificationcenter
    waybar
    swaysome

    grim
    slurp
    swappy
    font-awesome_5

    gamescope
    mangohud

    jq
    wtype
    wl-clipboard
    cliphist

    libinput-gestures

    playerctl

    networkmanagerapplet
    blueman
    polkit_gnome
    pavucontrol
    gnome-themes-extra
    kdePackages.breeze-icons
  ];
}
