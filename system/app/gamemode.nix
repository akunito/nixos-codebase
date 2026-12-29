{ config, pkgs, systemSettings, userSettings, lib, ... }:

let

  ppdHold = config.services.power-profiles-daemon.enable;
  ppdHoldStart = pkgs.writeShellScript "gamemode-ppd-hold" ''
    exec ${pkgs.systemd}/bin/systemd-run --user --unit=gamemode-ppd-hold --collect -q \
      ${config.services.power-profiles-daemon.package}/bin/powerprofilesctl launch -p performance -r gamemode \
      ${pkgs.coreutils}/bin/sleep infinity
  '';

  customStart = lib.optional ppdHold "${ppdHoldStart}";
  customEnd = lib.optional ppdHold "${pkgs.systemd}/bin/systemctl --user stop gamemode-ppd-hold.service";
in
{
  environment.systemPackages = lib.mkIf (systemSettings.gamemodeEnable == true) [ pkgs.gamemode ];

  users.users = lib.mkIf (systemSettings.gamemodeEnable == true) { ${userSettings.username} = { extraGroups = [ "gamemode" ]; }; };

  programs.gamemode = lib.mkIf (systemSettings.gamemodeEnable == true) {
    enable = true;
    settings = {
      general = {
        inhibit_screensaver = 1;
      };
    }
    // lib.optionalAttrs (customStart != [ ] || customEnd != [ ]) {
      custom = { start = customStart; end = customEnd; };
    };
  };

  assertions = lib.mkIf (systemSettings.gamemodeEnable == true) (map (line: {
    assertion = builtins.stringLength line <= 196;
    message = "gamemode.nix: [custom] line longer than inih's 196-byte limit, wrap it in writeShellScript: ${line}";
  }) ((map (c: "start=${c}") customStart) ++ (map (c: "end=${c}") customEnd)));

  systemd.user.services = lib.mkIf (systemSettings.gamemodeEnable == true) {
    gamemoded.restartTriggers =
      [ config.environment.etc."gamemode.ini".source config.security.wrappers.gamemoded.source ];
  };
}
