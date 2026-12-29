{
  config,
  pkgs,
  lib,
  userSettings,
  systemSettings,
  ...
}:

let
  hyper = "Mod4+Control+Mod1";
  useFx = systemSettings.swayUseSwayfx or true;

  zeroScaling = systemSettings.swayXwaylandZeroScaling or false;
  xwaylandDpi = toString (systemSettings.swayXwaylandDpi or 96);
  windowStacking = systemSettings.swayWindowStacking or false;
  swayPkg = if useFx then pkgs.swayfx else pkgs.sway;

  fxOff = lib.optionalString useFx ", blur disable, shadows disable";

  scripts = config.user.wm.sway._internal.scripts;
  set-sway-theme-vars = scripts.setSwayThemeVars;
  set-sway-systemd-session-vars = scripts.setSwaySystemdSessionVars;
  write-sway-portal-env = scripts.writeSwayPortalEnv;
  write-sway-session-env = scripts.writeSwaySessionEnv;
  sway-session-refresh-env = scripts.swaySessionRefreshEnv;
  rebuild-ksycoca = scripts.rebuildKsycoCa;

  walletRules = lib.concatMapStringsSep "\n" (c:
    "for_window [${c}] ${lib.optionalString (systemSettings.swayPrimaryMonitor != null) "move to output \"${systemSettings.swayPrimaryMonitor}\", "}floating enable, sticky enable"
  ) [ ''app_id="^org\.kde\.(ksecretd|kwalletd[56])$"'' ''app_id="kwallet-query"'' ''title="^(KDE Wallet Service|KWallet|kwallet)$"'' ''class="(?i)^kwalletmanager[56]?$"'' ];

  sway-focus-primary-output = pkgs.writeShellApplication {
    name = "sway-focus-primary-output";
    runtimeInputs = with pkgs; [
      sway
      jq
    ];
    text = ''
      #!/bin/bash
      set -euo pipefail

      PRIMARY="${
        if systemSettings.swayPrimaryMonitor != null then systemSettings.swayPrimaryMonitor else ""
      }"
      if [ -z "$PRIMARY" ]; then
        exit 0
      fi

      swaymsg focus output "$PRIMARY" >/dev/null 2>&1 || true

      SEAT="$(swaymsg -t get_seats 2>/dev/null | jq -r '.[0].name // "seat0"' 2>/dev/null || echo "seat0")"
      read -r X Y W H < <(
        swaymsg -t get_outputs 2>/dev/null | jq -r --arg primary "$PRIMARY" '
          .[]
          | select(
              (.name == $primary)
              or ((.make + " " + .model + " " + .serial) == $primary)
            )
          | .rect
          | "\(.x) \(.y) \(.width) \(.height)"
        ' 2>/dev/null | head -n1
      )

      if [ -n "''${X:-}" ] && [ -n "''${W:-}" ]; then
        CX=$((X + W / 2))
        CY=$((Y + H / 2))
        swaymsg "seat $SEAT cursor set $CX $CY" >/dev/null 2>&1 || true
      fi

      exit 0
    '';
  };

  parseLayout =
    entry:
    let
      parts = lib.splitString "(" entry;
    in
    if lib.length parts > 1 then
      {
        layout = lib.head parts;
        variant = lib.removeSuffix ")" (lib.elemAt parts 1);
      }
    else
      {
        layout = entry;
        variant = "";
      };

  parsedLayouts = map parseLayout systemSettings.swayKeyboardLayouts;
  xkbLayouts = lib.concatStringsSep "," (map (x: x.layout) parsedLayouts);
  xkbVariants = lib.concatStringsSep "," (map (x: x.variant) parsedLayouts);

  sway-lock = pkgs.writeShellApplication {
    name = "sway-lock";
    runtimeInputs = [ pkgs.procps pkgs.swaylock-effects ];
    text = ''
      if pgrep -x swaylock >/dev/null; then exit 0; fi
      [ "''${1:-}" != held ] || exit 1
      exec swaylock --daemonize --clock --indicator --indicator-radius 100 --indicator-thickness 7 \
        --effect-vignette 0.5:0.5 --ring-color bb00cc --key-hl-color 880033 --color 000000
    '';
  };

  swaylock-with-grace = pkgs.writeShellApplication {
    name = "swaylock-with-grace";
    runtimeInputs = with pkgs; [
      coreutils
      sway
      swayidle
      jq
      libnotify
      sway-lock
      systemd
      bc
      util-linux
    ];
    text = builtins.readFile ./scripts/swaylock-with-grace.sh;
  };

  sway-resume-monitors = pkgs.writeShellScript "sway-resume-monitors" ''
    ${pkgs.sway}/bin/swaymsg 'output * power on'
    ${pkgs.coreutils}/bin/sleep 0.5
    ${pkgs.systemd}/bin/systemctl --user start swww-restore.service
  '';

  sway-refresh-wallpaper = pkgs.writeShellScript "sway-refresh-wallpaper" ''
    ${pkgs.sway}/bin/swaymsg 'output * power off'
    ${pkgs.coreutils}/bin/sleep 0.3
    ${pkgs.sway}/bin/swaymsg 'output * power on'
    ${pkgs.coreutils}/bin/sleep 0.5
    ${pkgs.systemd}/bin/systemctl --user start swww-restore.service
  '';

  keyboard-layout-switch = pkgs.writeShellApplication {
    name = "keyboard-layout-switch";
    runtimeInputs = with pkgs; [
      sway
      jq
      libnotify
    ];
    text = ''
      #!/bin/bash
      set -euo pipefail

      swaymsg input type:keyboard xkb_switch_layout next

      sleep 0.1

      CURRENT_LAYOUT=$(swaymsg -t get_inputs --raw | \
        jq -r '.[] | select(.type == "keyboard") | .xkb_active_layout_name' | \
        head -n1)

      notify-send -t 2000 "Keyboard Layout" "$CURRENT_LAYOUT"
    '';
  };
in
{
  home.sessionVariables = {
    XDG_MENU_PREFIX = "plasma-";
    _JAVA_AWT_WM_NONREPARENTING = "1";
  };

  home.packages = [ swaylock-with-grace sway-lock ];

  services.swayidle = {
    enable = true;
    timeouts =
      [
        {
          timeout = systemSettings.swayIdleLockTimeout;
          command = "${swaylock-with-grace}/bin/swaylock-with-grace";
        }
      ]
      ++ lib.optionals (systemSettings.swayIdleDisableMonitorPowerOff != true) [
        {
          timeout = systemSettings.swayIdleMonitorOffTimeout;
          command = "${pkgs.sway}/bin/swaymsg 'output * power off'";
          resumeCommand = "${sway-resume-monitors}";
        }
      ]
      ++ [
        {
          timeout = systemSettings.swayIdleSuspendTimeout;
          command = "${pkgs.systemd}/bin/systemctl suspend";
        }
      ];
  };

  systemd.user.services.sway-sleep-lock = {
    Unit = {
      Description = "Lock the session before every sleep, restore outputs after resume";
      Requisite = [ "sway-session.target" ];
      PartOf = [ "sway-session.target" ];
      After = [ "sway-session.target" ];
    };
    Service = {
      EnvironmentFile = [ "-%t/sway-session.env" ];
      ExecStart = "${pkgs.swayidle}/bin/swayidle -w before-sleep '${sway-lock}/bin/sway-lock' after-resume '${sway-resume-monitors}' lock '${sway-lock}/bin/sway-lock'";
      Restart = "always";
      RestartSec = "2";
    };
    Install.WantedBy = [ "sway-session.target" ];
  };

  wayland.windowManager.sway = {
    enable = true;
    package = swayPkg;
    checkConfig = false;

    systemd.extraCommands = [
      "${write-sway-session-env}/bin/write-sway-session-env"
      "systemctl --user reset-failed"
      "systemctl --user start sway-session.target"
    ];

    config = {
      modifier = "Mod4";
      bars = [ ];

      gaps = {
        inner = 8;
      };

      keybindings =
        lib.mkMerge [
        (lib.mkIf userSettings.zenBrowserEnable {
          "${hyper}+z" =
            "exec ${config.home.homeDirectory}/.config/sway/scripts/app-toggle.sh zen-beta zen-beta";
        })
        (lib.mkIf systemSettings.nwgDisplaysEnable {
          "${hyper}+Shift+d" = "exec nwg-displays";
        })
        {
          "${hyper}+Shift+r" = "reload";

          "${hyper}+F5" = "exec ${sway-refresh-wallpaper}";

          "${hyper}+Return" = "exec ${keyboard-layout-switch}/bin/keyboard-layout-switch";
        }
        {

          "${hyper}+space" = "exec rofi -show combi -show-icons";

          "${hyper}+period" = "exec rofi -show emoji";

          "${hyper}+slash" = "exec rofi -show filebrowser";

          "${hyper}+Tab" =
            "exec ${config.home.homeDirectory}/.config/sway/scripts/window-overview-grouped.sh";

          "Mod4+Tab" = "workspace back_and_forth";

          "Mod4+l" = "exec ${swaylock-with-grace}/bin/swaylock-with-grace";

          "XF86AudioLowerVolume" = "exec ${pkgs.swayosd}/bin/swayosd-client --output-volume lower";
          "XF86AudioRaiseVolume" = "exec ${pkgs.swayosd}/bin/swayosd-client --output-volume raise";
          "XF86AudioMute" = "exec ${pkgs.swayosd}/bin/swayosd-client --output-volume mute-toggle";
          "XF86AudioMicMute" = "exec ${pkgs.swayosd}/bin/swayosd-client --input-volume mute-toggle";
          "${hyper}+XF86AudioMute" =
            "exec ${config.home.homeDirectory}/.config/sway/scripts/idle-inhibit.sh toggle";

          "XF86MonBrightnessDown" = "exec ${pkgs.swayosd}/bin/swayosd-client --brightness lower";
          "XF86MonBrightnessUp" = "exec ${pkgs.swayosd}/bin/swayosd-client --brightness raise";

          "XF86AudioPlay" = "exec ${pkgs.playerctl}/bin/playerctl play-pause";
          "XF86AudioNext" = "exec ${pkgs.playerctl}/bin/playerctl next";
          "XF86AudioPrev" = "exec ${pkgs.playerctl}/bin/playerctl previous";
          "XF86AudioStop" = "exec ${pkgs.playerctl}/bin/playerctl stop";

          "${hyper}+Shift+x" = "exec ${config.home.homeDirectory}/.config/sway/scripts/screenshot.sh full";
          "${hyper}+Shift+c" = "exec ${config.home.homeDirectory}/.config/sway/scripts/screenshot.sh area";
          "Print" = "exec ${config.home.homeDirectory}/.config/sway/scripts/screenshot.sh area";
          "Shift+Print" = "exec ${config.home.homeDirectory}/.config/sway/scripts/screenshot.sh clipboard";
          "Ctrl+Alt+c" = "exec sh -c 'cat \"$XDG_RUNTIME_DIR/last-screenshot-path\" 2>/dev/null | ${pkgs.wl-clipboard}/bin/wl-copy --type text/plain'";

          "${hyper}+T" = "exec ${config.home.homeDirectory}/.config/sway/scripts/app-toggle.sh kitty kitty";
          "${hyper}+A" =
            "exec ${config.home.homeDirectory}/.config/sway/scripts/app-toggle.sh blueman-manager blueman-manager";
          "${hyper}+Shift+h" =
            "exec ${config.home.homeDirectory}/.config/sway/scripts/waybar-toggle.sh";
          "${hyper}+Shift+a" =
            "exec ${config.home.homeDirectory}/.config/sway/scripts/app-toggle.sh org.pulseaudio.pavucontrol pavucontrol";

          "${hyper}+q" = "exec ${config.home.homeDirectory}/.config/sway/scripts/workspace-nav-prev.sh";
          "${hyper}+w" = "exec ${config.home.homeDirectory}/.config/sway/scripts/workspace-nav-next.sh";
          "${hyper}+Shift+q" =
            "exec ${config.home.homeDirectory}/.config/sway/scripts/workspace-move-prev.sh";
          "${hyper}+Shift+w" =
            "exec ${config.home.homeDirectory}/.config/sway/scripts/workspace-move-next.sh";

          "${hyper}+Shift+Left" = "move container to output left";
          "${hyper}+Shift+Right" = "move container to output right";

          "${hyper}+Left" = "focus output left";
          "${hyper}+Right" = "focus output right";
          "${hyper}+Up" = "focus output up";
          "${hyper}+Down" = "focus output down";

          "${hyper}+h" = "focus left";
          "${hyper}+j" = "focus down";
          "${hyper}+k" = "focus up";
          "${hyper}+f" = "fullscreen toggle";
          "${hyper}+F9" = "exec swaymsg '[app_id=gamescope] fullscreen enable' 2>/dev/null; swaymsg '[class=gamescope] fullscreen enable' 2>/dev/null; swaymsg '[class=Gamescope] fullscreen enable' 2>/dev/null";
          "${hyper}+Shift+space" = "floating toggle";

          "${hyper}+Shift+j" = "exec ${config.home.homeDirectory}/.config/sway/scripts/window-move.sh left";
          "${hyper}+colon" = "exec ${config.home.homeDirectory}/.config/sway/scripts/window-move.sh right";
          "${hyper}+Shift+k" = "exec ${config.home.homeDirectory}/.config/sway/scripts/window-move.sh down";
          "${hyper}+Shift+l" = "exec ${config.home.homeDirectory}/.config/sway/scripts/window-move.sh up";

          "${hyper}+Shift+comma" = "focus left";
          "${hyper}+question" = "focus right";
          "${hyper}+less" = "focus down";
          "${hyper}+greater" = "focus up";

          "${hyper}+Shift+u" = "resize shrink width 5 ppt";
          "${hyper}+Shift+p" = "resize grow width 5 ppt";
          "${hyper}+Shift+i" = "resize grow height 5 ppt";
          "${hyper}+Shift+o" = "resize shrink height 5 ppt";

          "${hyper}+Escape" = "kill";
          "${hyper}+Shift+f" = "floating toggle";
          "${hyper}+Shift+s" = "sticky toggle";
          "${hyper}+Shift+g" = "fullscreen toggle";

          "${hyper}+minus" = "scratchpad show";
          "${hyper}+Shift+minus" = "move scratchpad";

          "${hyper}+Shift+v" =
            "exec sh -c '${pkgs.cliphist}/bin/cliphist -db-path \"$XDG_RUNTIME_DIR/cliphist.db\" list | ${pkgs.rofi}/bin/rofi -dmenu | ${pkgs.cliphist}/bin/cliphist -db-path \"$XDG_RUNTIME_DIR/cliphist.db\" decode | ${pkgs.wl-clipboard}/bin/wl-copy'";

          "${hyper}+Shift+BackSpace" = "exec rofi -show power -show-icons";

          "${hyper}+e" =
            "exec ${config.home.homeDirectory}/.config/sway/scripts/app-toggle.sh org.kde.dolphin dolphin";

          "${hyper}+Shift+End" =
            "exec swaynag -t warning -m 'You pressed the exit shortcut. Do you really want to exit Sway? This will end your Wayland session.' -b 'Yes, exit Sway' '~/.config/sway/scripts/graceful-quit.sh; swaymsg exit'";
        }
        {
          "${hyper}+1" = "exec ${pkgs.swaysome}/bin/swaysome focus 1";
          "${hyper}+2" = "exec ${pkgs.swaysome}/bin/swaysome focus 2";
          "${hyper}+3" = "exec ${pkgs.swaysome}/bin/swaysome focus 3";
          "${hyper}+4" = "exec ${pkgs.swaysome}/bin/swaysome focus 4";
          "${hyper}+5" = "exec ${pkgs.swaysome}/bin/swaysome focus 5";
          "${hyper}+6" = "exec ${pkgs.swaysome}/bin/swaysome focus 6";
          "${hyper}+7" = "exec ${pkgs.swaysome}/bin/swaysome focus 7";
          "${hyper}+8" = "exec ${pkgs.swaysome}/bin/swaysome focus 8";
          "${hyper}+9" = "exec ${pkgs.swaysome}/bin/swaysome focus 9";
          "${hyper}+0" = "exec ${pkgs.swaysome}/bin/swaysome focus 10";

          "${hyper}+Shift+1" = "exec ${pkgs.swaysome}/bin/swaysome move 1";
          "${hyper}+Shift+2" = "exec ${pkgs.swaysome}/bin/swaysome move 2";
          "${hyper}+Shift+3" = "exec ${pkgs.swaysome}/bin/swaysome move 3";
          "${hyper}+Shift+4" = "exec ${pkgs.swaysome}/bin/swaysome move 4";
          "${hyper}+Shift+5" = "exec ${pkgs.swaysome}/bin/swaysome move 5";
          "${hyper}+Shift+6" = "exec ${pkgs.swaysome}/bin/swaysome move 6";
          "${hyper}+Shift+7" = "exec ${pkgs.swaysome}/bin/swaysome move 7";
          "${hyper}+Shift+8" = "exec ${pkgs.swaysome}/bin/swaysome move 8";
          "${hyper}+Shift+9" = "exec ${pkgs.swaysome}/bin/swaysome move 9";
          "${hyper}+Shift+0" = "exec ${pkgs.swaysome}/bin/swaysome move 10";
        }
      ];

      startup = [
        {
          command = "${pkgs.dbus}/bin/dbus-update-activation-environment --systemd WAYLAND_DISPLAY XDG_CURRENT_DESKTOP SWAYSOCK XDG_DATA_DIRS VK_ICD_FILENAMES NODEVICE_SELECT _JAVA_AWT_WM_NONREPARENTING";
          always = true;
        }
        {
          command = "${pkgs.systemd}/bin/systemctl --user import-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP SWAYSOCK XDG_DATA_DIRS VK_ICD_FILENAMES NODEVICE_SELECT _JAVA_AWT_WM_NONREPARENTING";
          always = true;
        }
        {
          command = "${sway-focus-primary-output}/bin/sway-focus-primary-output";
          always = false;
        }
        {
          command = "${rebuild-ksycoca}/bin/rebuild-ksycoca";
          always = false;
        }
        {
          command = "${set-sway-theme-vars}/bin/set-sway-theme-vars";
          always = true;
        }
        {
          command = "${set-sway-systemd-session-vars}/bin/set-sway-systemd-session-vars";
          always = true;
        }
        {
          command = "${write-sway-portal-env}/bin/write-sway-portal-env";
          always = true;
        }
        {
          command = "${sway-session-refresh-env}/bin/sway-session-refresh-env";
          always = true;
        }
      ]
      ++ lib.optionals (systemSettings.swaysomeNativeGroups or false) [
        {
          command = "${config.home.homeDirectory}/.config/sway/scripts/swaysome-groups-startup.sh";
          always = false;
        }
      ];

    };

    extraConfig = ''
      ${lib.optionalString zeroScaling ''
      xwayland_zero_scaling yes
      xwayland_dpi ${xwaylandDpi}
      ''}
      default_border pixel 2

      
      popup_during_fullscreen ignore

      focus_on_window_activation urgent

      floating_modifier Mod1

      include ~/.config/sway/outputs
      include ~/.config/sway/workspaces

      workspace_auto_back_and_forth yes

      ${lib.concatStringsSep "\n" (
        lib.concatMap (
          p:
          map (i: "workspace ${toString i} output \"${p.criteria}\"") (
            lib.range (p.group * 10 + 1) (p.group * 10 + 10)
          )
        ) (systemSettings.swayWorkspaceOutputPins or [ ])
      )}

      ${lib.optionalString windowStacking ''
      bindsym --whole-window ${hyper}+button4 z raise
      bindsym --whole-window ${hyper}+button5 z lower
      bindsym --whole-window ${hyper}+button2 pin toggle
      ''}

      ${lib.optionalString useFx ''
      corner_radius 12
      blur enable
      blur_xray disable
      blur_passes 3
      blur_radius 5
      shadows enable
      shadow_blur_radius 20
      shadow_color #00000070

      default_dim_inactive 0.1

      layer_effects "waybar" blur disable
      layer_effects "waybar" corner_radius 0
      ''}

      input type:keyboard xkb_numlock enabled

      input type:keyboard {
        xkb_layout "${xkbLayouts}"
        xkb_variant "${xkbVariants}"
        xkb_numlock enabled
      }

      input "type:touchpad" {
        dwt enabled
        tap enabled
        natural_scroll enabled
        middle_emulation enabled
        accel_profile adaptive
        pointer_accel 0.5
      }
      for_window [app_id="kitty"] floating enable
      for_window [app_id="rofi"] floating enable

      for_window [app_id="org.pulseaudio.pavucontrol"] floating enable, sticky enable
      for_window [app_id="org.kde.dolphin"] floating enable, sticky enable
      for_window [app_id="nwg-displays"] floating enable, sticky enable
      for_window [app_id="nm-connection-editor"] floating enable
      for_window [app_id="blueman-manager"] floating enable, sticky enable
      for_window [app_id="swappy"] floating enable, sticky enable
      for_window [app_id="swaync"] floating enable
      for_window [app_id="lact"] floating enable, sticky enable
      for_window [title="LACT"] floating enable, sticky enable
      for_window [class="lact"] floating enable, sticky enable
      for_window [class="LACT"] floating enable, sticky enable

      for_window [app_id="gamescope"] fullscreen enable, inhibit_idle focus${fxOff}
      for_window [class="gamescope"] fullscreen enable, inhibit_idle focus${fxOff}
      for_window [class="Gamescope"] fullscreen enable, inhibit_idle focus${fxOff}
      no_focus [app_id="swaync"]

      for_window [class="^steam_app_"] inhibit_idle focus, fullscreen enable

      ${walletRules}

      focus_follows_mouse yes

      mouse_warping output
    ''
    ;
  };

  xdg.configFile."gamemode.ini" = lib.mkIf (systemSettings.gamemodeEnable == true) {
    text = ''
      [custom]
      start=${pkgs.systemd}/bin/systemctl --user stop swayidle.service
      end=${pkgs.systemd}/bin/systemctl --user start swayidle.service
    '';
  };

  assertions =
    let
      binds = builtins.attrNames config.wayland.windowManager.sway.config.keybindings;
      folded = map lib.toLower binds;
      dupes = lib.unique (lib.filter (k: lib.count (x: x == k) folded > 1) folded);
    in
    [
      {
        assertion = dupes == [ ];
        message =
          "sway: these keybindings collide once sway case-folds the keysym "
          + "(uppercase does not mean Shift -- write Shift+ explicitly): "
          + lib.concatStringsSep ", " dupes;
      }
    ];
}
