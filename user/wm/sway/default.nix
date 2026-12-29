{ lib, ... }:
{
  options.user.wm.sway._internal = lib.mkOption {
    internal = true;
    default = { };
    description = "Scripts that the modules of this directory pass to each other.";
    type = lib.types.submodule {
      options.scripts = lib.mkOption {
        internal = true;
        default = { };
        type = lib.types.attrsOf lib.types.package;
      };
    };
  };
  imports = [
    ../../app/terminal/kitty.nix
    ../../app/swww/swww.nix
    ../../shell/sh.nix
    ./session-env.nix
    ./session-systemd.nix
    ./notification-output.nix
    ./nwg-displays.nix
    ./swayfx-config.nix
    ./extras.nix
    ./kde-apps.nix
    ./bt-audio-default.nix
  ];
}
