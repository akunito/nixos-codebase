{ config, pkgs, lib, systemSettings, userSettings, ... }:

let
  nvidiaSettingsBin =
    if builtins.hasAttr "nvidia-settings" pkgs
    then "${pkgs.nvidia-settings}/bin/nvidia-settings"
    else "";
  intelGpuTopBin =
    if builtins.hasAttr "intel-gpu-tools" pkgs
    then "${pkgs.intel-gpu-tools}/bin/intel_gpu_top"
    else "";
  lactBin =
    if builtins.hasAttr "lact" pkgs
    then "${pkgs.lact}/bin/lact"
    else "";

  hexToRgba = hex: alphaHex:
    let
      hexDigitToDec = d:
        if d == "0" then 0
        else if d == "1" then 1
        else if d == "2" then 2
        else if d == "3" then 3
        else if d == "4" then 4
        else if d == "5" then 5
        else if d == "6" then 6
        else if d == "7" then 7
        else if d == "8" then 8
        else if d == "9" then 9
        else if d == "a" || d == "A" then 10
        else if d == "b" || d == "B" then 11
        else if d == "c" || d == "C" then 12
        else if d == "d" || d == "D" then 13
        else if d == "e" || d == "E" then 14
        else if d == "f" || d == "F" then 15
        else 0;
      hexToDec = hexStr:
        let
          d1 = builtins.substring 0 1 hexStr;
          d2 = builtins.substring 1 1 hexStr;
        in
          hexDigitToDec d1 * 16 + hexDigitToDec d2;
      r = hexToDec (builtins.substring 0 2 hex);
      g = hexToDec (builtins.substring 2 2 hex);
      b = hexToDec (builtins.substring 4 2 hex);
      alpha = (hexToDec alphaHex) / 255.0;
      alphaStr = builtins.substring 0 5 (toString alpha);
    in
      "rgba(${toString r}, ${toString g}, ${toString b}, ${alphaStr})";
  
  notificationOutput = import ./notification-output-lib.nix { inherit config systemSettings; };

  sharedModules = {
        clock = {
          format = "{:%Y-%m-%d %H:%M}";
          format-alt = "{:%A, %B %d, %Y (%R)}";
          tooltip-format = "<tt><small>{calendar}</small></tt>";
          calendar = {
            mode = "year";
            mode-mon-col = 3;
            weeks-pos = "right";
            on-scroll = 1;
            on-click-right = "mode";
            format = {
              months = "<b>{}</b>";
              days = "{}";
              weeks = "<b>W{}</b>";
              weekdays = "<b>{}</b>";
              today = "<b><u>{}</u></b>";
            };
          };
          actions = {
            on-click-right = "mode";
            on-click-forward = "tz_up";
            on-click-backward = "tz_down";
            on-scroll-up = "shift_up";
            on-scroll-down = "shift_down";
          };
        };
        
        pulseaudio = {
          format = "{volume}% {icon}";
          format-bluetooth = "{icon} {volume}% {format_source}";
          format-bluetooth-muted = "󰂲 {format_source}";
          format-muted = "0% 󰝟";
          format-source = "{volume}% 󰍬";
          format-source-muted = "󰍭";
          format-icons = {
            headphone = "󰋋";
            hands-free = "󰋎";
            headset = "󰋎";
            phone = "󰄜";
            portable = "󰓃";
            car = "󰄋";
            default = [ "󰕿" "󰖀" "󰕾" ];
          };
          on-click = "${pkgs.sway}/bin/swaymsg exec \"${pkgs.bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/app-toggle.sh org.pulseaudio.pavucontrol ${pkgs.pavucontrol}/bin/pavucontrol\"";
          on-click-right = "${pkgs.pulseaudio}/bin/pactl set-sink-mute @DEFAULT_SINK@ toggle";
        };
        
        battery = {
          states = {
            warning = 30;
            critical = 15;
          };
          format = "{capacity}% {icon}";
          format-charging = "󰂄 {capacity}%";
          format-plugged = "󰂄 {capacity}%";
          format-alt = "{icon} {time}";
          format-icons = [ "󰁺" "󰁻" "󰁼" "󰁽" "󰁾" "󰁿" "󰂀" "󰂁" "󰂂" "󰁹" ];
        };
        
    tray = {
      icon-spacing = 8;
      tooltip = true;
    };
    
  };

  stylixForSway =
    systemSettings.stylixEnable == true
    && (userSettings.wm != "plasma6" || systemSettings.swayBesidePlasmaEnable == true);

  mkSwaysomeGroupIcons = group: groupIcon: groupColor:
    builtins.listToAttrs (builtins.genList (d:
      let
        digit = d;
        ws = toString (group * 10 + digit + 1);
        lastDigit = if digit == 9 then 0 else digit + 1;
        label = if lastDigit == 0 then "10" else toString lastDigit;
      in
      {
        name = ws;
        value =
          if stylixForSway
          then "<span foreground='#${groupColor}'>${groupIcon}</span> ${label}"
          else "${groupIcon} ${label}";
      }
    ) 10);

  swaysomeWorkspaceIcons =
    (mkSwaysomeGroupIcons 0 "󰍹" config.lib.stylix.colors.base0B) //
    (mkSwaysomeGroupIcons 1 "󰍹" config.lib.stylix.colors.base0C) //
    (mkSwaysomeGroupIcons 2 "󰍹" config.lib.stylix.colors.base08) //
    (mkSwaysomeGroupIcons 3 "󰍹" config.lib.stylix.colors.base0A) //
    (mkSwaysomeGroupIcons 4 "󰍹" config.lib.stylix.colors.base0E) //
    (mkSwaysomeGroupIcons 5 "󰍹" config.lib.stylix.colors.base0D);
  
  primaryWorkspaces = {
    disable-scroll = true;
    all-outputs = true;
    format = "{icon}";
    format-icons = swaysomeWorkspaceIcons // {
      default = "";
    };
  };
  
  secondaryWorkspaces = {
    disable-scroll = true;
    all-outputs = false;
    format = "{icon}";
    format-icons = swaysomeWorkspaceIcons // {
      default = "";
    };
  };
  
  primaryMonitor = if (systemSettings ? swayPrimaryMonitor && systemSettings.swayPrimaryMonitor != "") 
                   then systemSettings.swayPrimaryMonitor 
                   else null;
  hasPrimaryMonitor = primaryMonitor != null;

  modulesLeft = [
    "backlight"
    "battery"
    "pulseaudio"
    "custom/mic"
    "custom/cpu"
    "custom/cpu-temp"
    "custom/ram"
    "custom/gpu"
    "custom/gpu-temp"
    "custom/vram"
  ];
  modulesCenter = [ "sway/workspaces" ];
  modulesRight = [ "custom/idle" "custom/notifications" "tray" "clock" "custom/power-menu" ];

  barBase = {
    layer = "top";
    position = "top";
    height = 30;
    spacing = 0;
  };

  moduleDefs = {
    clock = sharedModules.clock;
    pulseaudio = sharedModules.pulseaudio;
    battery = sharedModules.battery;
    tray = sharedModules.tray;

    backlight = {
      format = "{percent}% ◐";
      scroll-step = 5;
      tooltip = false;
    };

    "custom/mic" = {
      return-type = "json";
      interval = 2;
      signal = 9;
      exec = "${pkgs.bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/waybar-mic.sh ${pkgs.pulseaudio}/bin/pactl";
      on-click = "${pkgs.sway}/bin/swaymsg exec \"${pkgs.bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/app-toggle.sh org.pulseaudio.pavucontrol ${pkgs.pavucontrol}/bin/pavucontrol\"";
      tooltip = true;
    };

    "custom/cpu" = {
      return-type = "json";
      interval = 2;
      exec = "${pkgs.bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/waybar-metrics.sh cpu";
      on-click = "${pkgs.kitty}/bin/kitty --title 'btop++ (System Monitor)' -e /run/current-system/sw/bin/btop";
      tooltip = true;
    };
    "custom/gpu" = {
      return-type = "json";
      interval = 2;
      exec = "${pkgs.bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/waybar-metrics.sh gpu";
      on-click = "${pkgs.bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/waybar-gpu-tool.sh ${systemSettings.gpuType} ${pkgs.kitty}/bin/kitty /run/current-system/sw/bin/btop ${lactBin} ${nvidiaSettingsBin} ${intelGpuTopBin}";
      tooltip = true;
    };
    "custom/vram" = {
      return-type = "json";
      interval = 2;
      exec = "${pkgs.bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/waybar-metrics.sh vram";
      on-click = "${pkgs.bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/waybar-gpu-tool.sh ${systemSettings.gpuType} ${pkgs.kitty}/bin/kitty /run/current-system/sw/bin/btop ${lactBin} ${nvidiaSettingsBin} ${intelGpuTopBin}";
      tooltip = true;
    };
    "custom/ram" = {
      return-type = "json";
      interval = 2;
      exec = "${pkgs.bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/waybar-metrics.sh ram";
      on-click = "${pkgs.kitty}/bin/kitty --title 'btop++ (System Monitor)' -e /run/current-system/sw/bin/btop";
      tooltip = true;
    };
    "custom/cpu-temp" = {
      return-type = "json";
      interval = 2;
      exec = "${pkgs.bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/waybar-metrics.sh cpu-temp";
      on-click = "${pkgs.kitty}/bin/kitty --title 'btop++ (System Monitor)' -e /run/current-system/sw/bin/btop";
      tooltip = true;
    };
    "custom/gpu-temp" = {
      return-type = "json";
      interval = 2;
      exec = "${pkgs.bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/waybar-metrics.sh gpu-temp";
      on-click = "${pkgs.bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/waybar-gpu-tool.sh ${systemSettings.gpuType} ${pkgs.kitty}/bin/kitty /run/current-system/sw/bin/btop ${lactBin} ${nvidiaSettingsBin} ${intelGpuTopBin}";
      tooltip = true;
    };

    "custom/notifications" = {
      return-type = "json";
      interval = 2;
      exec = "${pkgs.bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/waybar-notifications.sh ${pkgs.swaynotificationcenter}/bin/swaync-client${lib.optionalString notificationOutput.enable " ${notificationOutput.bin} ${notificationOutput.dir}"}";
      on-click = "${pkgs.swaynotificationcenter}/bin/swaync-client -t";
      on-click-right = "${pkgs.swaynotificationcenter}/bin/swaync-client -C";
      tooltip = true;
    } // lib.optionalAttrs notificationOutput.enable {
      on-click-middle = "${pkgs.sway}/bin/swaymsg exec \"${notificationOutput.bin} menu\"";
    };

    "custom/idle" = {
      return-type = "json";
      interval = "once";
      signal = 8;
      exec = "${pkgs.coreutils}/bin/env IDLE_ICON_FONT='${lib.optionalString stylixForSway "${config.stylix.fonts.sansSerif.name} Propo"}' ${pkgs.bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/idle-inhibit.sh status --json";
      on-click = "${pkgs.bash}/bin/bash ${config.home.homeDirectory}/.config/sway/scripts/idle-inhibit.sh toggle";
      tooltip = true;
    };

    "custom/power-menu" = {
      interval = 3600;
      exec = "${pkgs.coreutils}/bin/printf '⏻'";
      on-click = "${pkgs.sway}/bin/swaymsg exec \"rofi -show power -modi power:${config.home.homeDirectory}/.config/sway/scripts/rofi-power-mode.sh -show-icons\"";
      tooltip = true;
      tooltip-format = "Power menu";
    };
  };

  hmBar = workspaces: barBase // {
    modules-left = modulesLeft;
    modules-center = modulesCenter;
    modules-right = modulesRight;
    "sway/workspaces" = workspaces;
  } // moduleDefs;

  notificationCss = lib.optionalString notificationOutput.enable ''
    #custom-notifications.pinned { opacity: 0.45; padding-left: 10px; padding-right: 10px; }
    #custom-notifications.pinned.notification,
    window#waybar:hover #custom-notifications.pinned { opacity: 1; }
  '';

  waybarStyle = if (systemSettings.stylixEnable == true && (userSettings.wm != "plasma6" || systemSettings.swayBesidePlasmaEnable == true)) then ''
    * {
      border: none;
      border-radius: 12px;
      font-family: ${config.stylix.fonts.sansSerif.name}, Font Awesome, sans-serif;
      font-size: 13px;
      min-height: 0;
    }

    window#waybar {
      background-color: rgba(0, 0, 0, 0.001);
      border: 1px solid transparent;
      border-radius: 16px;
      margin: 8px 12px;
      padding: 0;
      color: #${config.lib.stylix.colors.base07};
      box-shadow: none;
    }

    window#waybar.hidden {
      opacity: 0.2;
    }

    #workspaces {
      margin: 4px 8px;
      padding: 0;
      border-radius: 12px;
      background-color: ${hexToRgba config.lib.stylix.colors.base01 "66"};
    }

    #workspaces button {
      min-width: 20px;
      padding: 0 5px;
      margin: 2px;
      border-radius: 10px;
      background-color: transparent;
      color: #${config.lib.stylix.colors.base05};
      transition: all 0.2s ease;
    }

    #workspaces button:hover {
      background-color: ${hexToRgba config.lib.stylix.colors.base02 "66"};
    }

    #workspaces button.focused {
      background-color: ${hexToRgba config.lib.stylix.colors.base02 "66"};
      box-shadow: 0 3px 12px ${hexToRgba config.lib.stylix.colors.base03 "80"}, 0 1px 4px ${hexToRgba config.lib.stylix.colors.base00 "60"};
    }

    #workspaces button.urgent {
      background-color: ${hexToRgba config.lib.stylix.colors.base08 "80"};
      color: #${config.lib.stylix.colors.base07};
      animation: urgent-pulse 2s ease-in-out infinite;
    }

    @keyframes urgent-pulse {
      0% { opacity: 1; }
      50% { opacity: 0.7; }
      100% { opacity: 1; }
    }

    #clock,
    #battery,
    #backlight,
    #pulseaudio,
    #tray,
    #custom-idle,
    #custom-mic,
    #custom-cpu,
    #custom-gpu,
    #custom-vram,
    #custom-ram,
    #custom-cpu-temp,
    #custom-gpu-temp,
    #custom-notifications,
    #custom-power-menu {
      margin: 4px 4px;
      padding: 4px 12px;
      border-radius: 10px;
      background-color: ${hexToRgba config.lib.stylix.colors.base01 "66"};
      color: #${config.lib.stylix.colors.base07};
      transition: all 0.2s ease;
    }

    #battery,
    #backlight,
    #custom-ram {
      color: #${config.lib.stylix.colors.base08};
    }

    #clock {
      color: #${config.lib.stylix.colors.base0C};
    }

    #pulseaudio,
    #custom-mic {
      color: #${config.lib.stylix.colors.base0C};
    }

    #custom-cpu,
    #custom-cpu-temp,
    #custom-notifications {
      color: #${config.lib.stylix.colors.base08};
    }

    #custom-gpu,
    #custom-vram,
    #custom-gpu-temp {
      color: #${config.lib.stylix.colors.base0C};
    }

    #custom-power-menu {
      color: #${config.lib.stylix.colors.base08};
    }

    #clock:hover,
    #battery:hover,
    #pulseaudio:hover,
    #custom-mic:hover,
    #custom-cpu:hover,
    #custom-gpu:hover,
    #custom-vram:hover,
    #custom-ram:hover,
    #custom-cpu-temp:hover,
    #custom-gpu-temp:hover,
    #custom-notifications:hover,
    #custom-power-menu:hover {
      background-color: ${hexToRgba config.lib.stylix.colors.base02 "80"};
    }

    #custom-notifications.hidden {
      margin: 0;
      padding: 0;
      background-color: transparent;
      border-radius: 0;
    }

    #custom-idle {
      color: #${config.lib.stylix.colors.base0C};
      transition: all 0.2s ease;
    }

    #custom-idle:hover {
      background-color: ${hexToRgba config.lib.stylix.colors.base02 "66"};
      box-shadow: 0 2px 8px ${hexToRgba config.lib.stylix.colors.base03 "4D"};
    }

    #custom-idle.activated {
      color: #${config.lib.stylix.colors.base0B};
      background-color: ${hexToRgba config.lib.stylix.colors.base0B "33"};
      box-shadow: 0 2px 8px ${hexToRgba config.lib.stylix.colors.base0B "4D"};
    }

    #clock {
      font-weight: 600;
    }

    #battery.charging, #battery.plugged {
      color: #${config.lib.stylix.colors.base0B};
      background-color: ${hexToRgba config.lib.stylix.colors.base0B "33"};
    }

    @keyframes blink {
      to {
        background-color: #${config.lib.stylix.colors.base08};
        color: #${config.lib.stylix.colors.base07};
      }
    }

    #battery.critical:not(.charging) {
      background-color: ${hexToRgba config.lib.stylix.colors.base08 "99"};
      color: #${config.lib.stylix.colors.base07};
      animation-name: blink;
      animation-duration: 0.5s;
      animation-timing-function: linear;
      animation-iteration-count: infinite;
      animation-direction: alternate;
    }

    label:focus {
      background-color: ${hexToRgba config.lib.stylix.colors.base02 "80"};
    }

    .modules-left {
      margin: 4px 4px;
      padding: 0;
      border-radius: 10px;
      background-color: ${hexToRgba config.lib.stylix.colors.base01 "66"};
    }

    #battery,
    #backlight,
    #pulseaudio,
    #custom-mic,
    #custom-cpu,
    #custom-gpu,
    #custom-vram,
    #custom-ram,
    #custom-cpu-temp,
    #custom-gpu-temp {
      margin: 0;
      border-radius: 0;
      background-color: transparent;
    }

    #pulseaudio.muted {
      color: #${config.lib.stylix.colors.base04};
      background-color: ${hexToRgba config.lib.stylix.colors.base04 "33"};
    }

    #tray {
      margin: 4px 4px;
      padding: 4px 8px;
      border-radius: 10px;
      background-color: ${hexToRgba config.lib.stylix.colors.base01 "66"};
      transition: all 0.2s ease;
    }

    #tray:hover {
      background-color: ${hexToRgba config.lib.stylix.colors.base02 "66"};
      box-shadow: 0 2px 8px ${hexToRgba config.lib.stylix.colors.base03 "4D"};
    }

    #tray > * {
      margin: 0 32px;
      padding: 0 6px;
    }

    #tray button {
      margin: 0 32px;
      padding: 0 6px;
      transition: all 0.2s ease;
    }

    #tray button:hover {
      background-color: ${hexToRgba config.lib.stylix.colors.base02 "4D"};
      border-radius: 6px;
    }

    #tray > *:first-child {
      margin-left: 0;
    }

    #tray > *:last-child {
      margin-right: 0;
    }

    #tray > .passive {
      -gtk-icon-effect: dim;
    }

    #tray > .needs-attention {
      -gtk-icon-effect: highlight;
      background-color: ${hexToRgba config.lib.stylix.colors.base08 "66"};
      border-radius: 8px;
    }
  '' else ''
    * {
      border: none;
      border-radius: 0;
      font-family: sans-serif;
      font-size: 13px;
      min-height: 0;
    }

    window#waybar {
      background-color: rgba(0, 0, 0, 0.001);
      border-bottom: 1px solid transparent;
      color: #ffffff;
    }

    #workspaces button {
      padding: 0 5px;
      background-color: transparent;
      color: #888888;
    }

    #workspaces button.focused {
      color: #ffffff;
    }

    #clock,
    #battery,
    #backlight,
    #pulseaudio,
    #tray,
    #custom-mic,
    #custom-cpu,
    #custom-gpu,
    #custom-vram,
    #custom-ram,
    #custom-cpu-temp,
    #custom-gpu-temp,
    #custom-notifications {
      padding: 0 10px;
      color: #ffffff;
    }

    #custom-notifications,
    #tray {
      opacity: 0;
      padding: 0;
    }

    window#waybar:hover #custom-notifications,
    window#waybar:hover #tray {
      opacity: 1;
      padding: 0 10px;
    }

    .modules-left {
      padding: 0;
      border-radius: 10px;
    }

    #battery,
    #backlight,
    #pulseaudio,
    #custom-mic,
    #custom-cpu,
    #custom-gpu,
    #custom-vram,
    #custom-ram,
    #custom-cpu-temp,
    #custom-gpu-temp {
      padding-left: 10px;
      padding-right: 10px;
      margin: 0;
    }

    #backlight,
    #pulseaudio,
    #custom-mic,
    #custom-cpu,
    #custom-gpu,
    #custom-vram,
    #custom-ram,
    #custom-cpu-temp,
    #custom-gpu-temp {
      border-left: 1px solid rgba(255,255,255,0.08);
    }
  '';
in {
  programs.waybar = {
    enable = true;
    systemd.enable = true;
    settings = (
      if hasPrimaryMonitor then
        [ ((hmBar primaryWorkspaces) // { output = primaryMonitor; }) ]
      else
        [ (hmBar secondaryWorkspaces) ]
    );
    style = waybarStyle + notificationCss;
  };

}
