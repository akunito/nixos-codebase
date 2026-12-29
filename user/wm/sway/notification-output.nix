{ config, pkgs, lib, systemSettings, ... }:

let
  this = import ./notification-output-lib.nix { inherit config systemSettings; };
  command = pkgs.writeShellScriptBin "notification-output" ''
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.jq pkgs.sway pkgs.swaynotificationcenter pkgs.systemd pkgs.util-linux ]}:$PATH
    export NOTIFICATION_OUTPUT_DIR=${lib.escapeShellArg this.dir}
    export NOTIFICATION_OUTPUT_BASE=${lib.escapeShellArg "${config.xdg.configHome}/swaync/config.json"}
    export NOTIFICATION_OUTPUT_DEFAULT=${lib.escapeShellArg (if (systemSettings.swayncDefaultOutput or null) == null then "" else systemSettings.swayncDefaultOutput)}
    export NOTIFICATION_OUTPUT_CMD=${lib.escapeShellArg this.bin}
    exec ${pkgs.bash}/bin/bash ${./scripts/notification-output.sh} "$@"
  '';
  fallback = pkgs.writeShellScript "notification-output-fallback" ("PATH=${pkgs.coreutils}/bin\n" + builtins.readFile ./scripts/notification-output-fallback.sh);
  movable = systemSettings.swayncMovableEnable or false;
  filters = lib.optional movable ''."notification-drag" = "move"''
    ++ lib.optional this.enable ''
      .widgets |= ((index("dnd") // (index("notifications") - 1)) as $i
        | .[:$i + 1] + ["label#notification-output", "buttons-grid#notification-output"] + .[$i + 1:])
      | ."widget-config"."label#notification-output" = { "text": "Where notifications appear", "max-lines": 1 }
      | ."widget-config"."buttons-grid#notification-output" = {
          "buttons-per-row": 1,
          "actions": [ { "label": "Where I am working", "type": "toggle", "active": true, "command": "${this.bin} auto" } ] }
    '';
  swayncConfig = pkgs.runCommand "swaync-config.json" { nativeBuildInputs = [ pkgs.jq ]; } ''
    jq -e ${lib.escapeShellArg (lib.concatStringsSep " | " filters)} ${pkgs.swaynotificationcenter}/etc/xdg/swaync/config.json > $out
  '';
in
{
  config = lib.mkMerge [
    (lib.mkIf (this.enable || movable) { xdg.configFile."swaync/config.json".source = swayncConfig; })
    (lib.mkIf this.enable {
      home.packages = [ command ];

      systemd.user.services.swaync.Service = {
        ExecStartPre = [
          "-${pkgs.coreutils}/bin/timeout -k 1 5 ${this.bin} apply --before-start"
          "-${fallback} ${this.dir} ${config.xdg.configHome}/swaync/config.json"
        ];
        ExecStart = lib.mkForce "${pkgs.swaynotificationcenter}/bin/swaync -c ${this.dir}/config.json";
      };

      xdg.configFile."swaync/style.css".text = ''
        .widget-label.notification-output > label {
          font-size: 1.1rem;
        }
        .widget-buttons-grid.notification-output flowboxchild > button.toggle:checked {
          background: var(--bg-selected);
          color: var(--text-color);
        }
      '';
    })
  ];
}
