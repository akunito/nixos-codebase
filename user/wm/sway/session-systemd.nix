{ config, pkgs, lib, systemSettings, userSettings, pkgs-unstable ? pkgs, pkgs-stable ? pkgs, ... }:

let
  waybarIdleRefresh = pkgs.writeShellScript "waybar-idle-refresh"
    "exec ${pkgs.procps}/bin/pkill -RTMIN+8 -x '(\\.waybar-wrapped|waybar)'";
  swayBound = {
    Requisite = [ "sway-session.target" ];
    StartLimitIntervalSec = 60;
    StartLimitBurst = 5;
  };
  swaySessionWatchStop = "${pkgs.systemd}/bin/systemctl --user stop sway-session.target";
  sessionTargets = [ "sway-session.target" "graphical-session.target" ];
  pullsTarget = lib.concatMap (type: lib.concatLists (lib.mapAttrsToList (name: unit:
    lib.optional ("${name}.${type}" != "sway-session.target"
      && lib.any (dep: lib.any (t: lib.elem t sessionTargets) (lib.concatMap (lib.splitString " ") (lib.toList (unit.Unit.${dep} or [ ]))))
        [ "BindsTo" "Requires" "Wants" "Upholds" ]) "${name}.${type}") config.systemd.user."${type}s"))
    [ "service" "socket" "timer" "path" "target" ];
in
{
    assertions = [{
      assertion = pullsTarget == [ ];
      message = "these user units start a session target without a compositor (BindsTo/Requires/Wants); use Requisite + PartOf + After: ${toString pullsTarget}";
    }];

    services.swayosd = {
      enable = true;
      topMargin = 0.5;
    };
    systemd.user.services.swayosd = {
      Unit = swayBound // {
        PartOf = [ "sway-session.target" ];
        After = [ "sway-session.target" ];
        StartLimitIntervalSec = lib.mkForce 60;
        StartLimitBurst = lib.mkForce 5;
      };
      Service.RestartSec = lib.mkForce "3s";
      Install.WantedBy = lib.mkForce [ "sway-session.target" ];
    };

    systemd.user.services.sway-session-watch = {
      Unit = {
        Description = "Stop sway-session.target when sway exits or crashes";
        PartOf = [ "sway-session.target" ];
        After = [ "sway-session.target" ];
        X-RestartIfChanged = "false";
      };
      Service = {
        Type = "simple";
        EnvironmentFile = [ "-%t/sway-session.env" ];
        ExecStart = "${pkgs.sway}/bin/swaymsg -m -t subscribe '[]'";
        ExecStopPost = swaySessionWatchStop;
        Restart = "no";
      };
      Install.WantedBy = [ "sway-session.target" ];
    };

    xdg.configFile."systemd/user/polkit-gnome-authentication-agent-1.service.d/10-session-bind.conf".text = ''
      [Unit]
      PartOf=graphical-session.target
      StartLimitIntervalSec=60
      StartLimitBurst=5
    '';

    systemd.user.targets."sway-session" = {
      Unit = {
        BindsTo = [ "graphical-session.target" ];
        After = [ "graphical-session.target" ];
      };
      Install = {
        WantedBy = [];
      };
    };

    systemd.user.services.waybar = let
      check-sway-ready = pkgs.writeShellScript "check-sway-ready" ''
        ${pkgs.procps}/bin/pkill -9 waybar 2>/dev/null || true
        sleep 0.2

        i=0
        while [ "$i" -lt 30 ]; do
          if [ -S "''${SWAYSOCK:-}" ]; then
            if ${pkgs.sway}/bin/swaymsg -t get_version >/dev/null 2>&1; then
              exit 0
            fi
          fi
          i=$((i + 1))
          sleep 0.2
        done
        echo "WARNING: Sway IPC not ready after 6s, starting waybar anyway" >&2
        exit 0
      '';
    in {
      Unit = {
        PartOf = [ "sway-session.target" ];
        After = [ "sway-session.target" "graphical-session.target" ];
      };
      Service = {
        EnvironmentFile = [ "-%t/sway-session.env" ];
        ExecStartPre = "${check-sway-ready}";
        KillMode = lib.mkForce "control-group";
        TimeoutStopSec = "5s";
      };
      Install = {
        WantedBy = lib.mkForce [ "sway-session.target" ];
      };
    };

    xdg.configFile."swaync/style.css" = lib.mkIf (systemSettings.swayncCriticalStyleEnable or false) {
      text = ''
        .notification-row .notification-background .notification.critical {
          background: rgb(140, 18, 24);
          border: 2px solid rgb(255, 90, 90);
        }
      '';
    };

    systemd.user.services.swaync = {
      Unit = swayBound // {
        Description = "Sway Notification Center";
        PartOf = [ "sway-session.target" ];
        After = [ "sway-session.target" ];
      };
      Service = {
        ExecStart = "${pkgs.swaynotificationcenter}/bin/swaync";
        Restart = "on-failure";
        RestartSec = "3s";
        EnvironmentFile = [ "-%t/sway-session.env" ];
      };
      Install = {
        WantedBy = [ "sway-session.target" ];
      };
    };

    systemd.user.services."nm-applet" = {
      Unit = {
        Description = "NetworkManager Applet";
        PartOf = [ "sway-session.target" ];
        Wants = [ "waybar.service" ];
        After = [ "sway-session.target" "waybar.service" ];
      };
      Service = {
        ExecStart = "${pkgs.networkmanagerapplet}/bin/nm-applet --indicator";
        Restart = "on-failure";
        RestartSec = "2s";
        EnvironmentFile = [ "-%t/sway-session.env" ];
      };
      Install = {
        WantedBy = lib.mkForce [ "sway-session.target" ];
      };
    };

    systemd.user.services."blueman-applet" = {
      Unit = {
        PartOf = [ "sway-session.target" ];
        Wants = [ "waybar.service" ];
        After = [ "sway-session.target" "waybar.service" ];
      };
      Service = {
        EnvironmentFile = [ "-%t/sway-session.env" ];
      };
      Install = {
        WantedBy = lib.mkForce [ "sway-session.target" ];
      };
    };

    systemd.user.services.cliphist = {
      Unit = swayBound // {
        Description = "Cliphist watcher (wl-paste)";
        PartOf = [ "sway-session.target" ];
        After = [ "sway-session.target" ];
      };
      Service = {
        ExecStart = "${pkgs.wl-clipboard}/bin/wl-paste --watch ${pkgs.cliphist}/bin/cliphist -db-path %t/cliphist.db -max-items 100 store";
        Restart = "on-failure";
        RestartSec = "3s";
        EnvironmentFile = [ "-%t/sway-session.env" ];
      };
      Install = {
        WantedBy = [ "sway-session.target" ];
      };
    };

    systemd.user.services.kwalletd6 = {
      Unit = swayBound // {
        Description = "KWallet daemon (Qt6)";
        PartOf = [ "sway-session.target" ];
        After = [ "sway-session.target" ];
      };
      Service = {
        ExecStart = "${pkgs.kdePackages.kwallet}/bin/kwalletd6";
        Restart = "on-failure";
        RestartSec = "3s";
        EnvironmentFile = [ "-%t/sway-session.env" ];
      };
      Install = {
        WantedBy = [ "sway-session.target" ];
      };
    };

    systemd.user.services.swayidle = {
      Unit = swayBound // {
        PartOf = [ "sway-session.target" ];
        After = [ "sway-session.target" ];
        ConditionPathExists = "!%t/idle-inhibit.on";
        StartLimitIntervalSec = 0;
      };
      Service = {
        EnvironmentFile = [ "-%t/sway-session.env" ];
        RestartSec = lib.mkForce "3s";
        RestartSteps = 5;
        RestartMaxDelaySec = 30;
        ExecStartPost = [ "-${waybarIdleRefresh}" ];
        ExecStopPost = [ "-${waybarIdleRefresh}" ];
      };
      Install = {
        WantedBy = lib.mkForce [ "sway-session.target" ];
      };
    };

    systemd.user.services."libinput-gestures" = lib.mkIf systemSettings.libinputGesturesEnable {
      Unit = {
        Description = "libinput-gestures";
        PartOf = [ "sway-session.target" ];
        After = [ "sway-session.target" ];
      };
      Service = {
        ExecStart = "${pkgs.libinput-gestures}/bin/libinput-gestures";
        Restart = "on-failure";
        RestartSec = "2s";
        EnvironmentFile = [ "-%t/sway-session.env" ];
      };
      Install = {
        WantedBy = [ "sway-session.target" ];
      };
    };

    systemd.user.services.sunshine = lib.mkIf (systemSettings.sunshineEnable == true) {
      Unit = {
        Description = "Sunshine (tray-ordered)";
        PartOf = [ "sway-session.target" ];
        Wants = [ "waybar.service" ];
        After = [ "sway-session.target" "waybar.service" ];
      };
      Service = {
        ExecStart = "${pkgs-stable.sunshine}/bin/sunshine";
        Restart = "on-failure";
        RestartSec = "2s";
        EnvironmentFile = [ "-%t/sway-session.env" ];
      };
      Install = {
        WantedBy = lib.optionals (systemSettings.sunshineAutoStart or false) [ "sway-session.target" ];
      };
    };

    systemd.user.services.swaybg = lib.mkIf (
      systemSettings.stylixEnable == true
      && (systemSettings.swwwEnable or false) != true
      && (userSettings.wm != "plasma6" || systemSettings.swayBesidePlasmaEnable == true)
    ) {
      Unit = {
        Description = "swaybg (Stylix wallpaper)";
        PartOf = [ "sway-session.target" ];
        After = [ "sway-session.target" ];
      };
      Service = {
        ExecStart = "${pkgs.swaybg}/bin/swaybg -i ${config.stylix.image} -m fill";
        Restart = "on-failure";
        RestartSec = "2s";
        EnvironmentFile = [ "-%t/sway-session.env" ];
      };
      Install = {
        WantedBy = [ "sway-session.target" ];
      };
    };

}

