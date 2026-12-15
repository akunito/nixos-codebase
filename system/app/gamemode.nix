{ config, pkgs, systemSettings, userSettings, lib, ... }:

let
  # When the local LLM is enabled, lock it out for the duration of a game so
  # inference never competes with the game for the GPU.
  #
  # ‼️ This MUST test both backends. It tested only llamaServerEnable, which
  # the Ollama swap on 2026-08-21 set to false — so from that day the hook was
  # not emitted at all and the automatic lock silently did nothing. The
  # consequence showed up on 2026-09-01 as an amdgpu command-submission fault
  # that killed a running Minecraft client (see system/app/ollama-server.nix).
  llamaLock = (systemSettings.llamaServerEnable or false) || (systemSettings.ollamaServerEnable or false);

  # gamemode's own governor switch (desiredgov=performance, always run, no off switch) leaves EPP stuck:
  # measured on DESK 2026-11-22 (amd-pstate-epp, ppd 0.30): before powersave/balance_performance,
  # during performance/performance, AFTER powersave/**performance** until ppd changes profile, and
  # re-setting the same ppd profile is a no-op. A ppd hold fixes it: during the game ppd's performance
  # profile; on release ppd re-applies its selected (persisted) profile, governor + EPP. ppd gets the
  # last word because gamemode restores the governor BEFORE running end scripts
  # (game_mode_context_leave, gamemode 1.8.2). The hold unit staying active from a user service
  # proved polkit allows it (a refused HoldProfile exits at once). Any profile set during the game
  # (applet, PowerDevil, powerprofilesctl set) drops the hold; ppd also drops it if the holder dies.
  ppdHold = config.services.power-profiles-daemon.enable;
  ppdHoldStart = pkgs.writeShellScript "gamemode-ppd-hold" ''
    exec ${pkgs.systemd}/bin/systemd-run --user --unit=gamemode-ppd-hold --collect -q \
      ${config.services.power-profiles-daemon.package}/bin/powerprofilesctl launch -p performance -r gamemode \
      ${pkgs.coreutils}/bin/sleep infinity
  '';

  customStart = lib.optional llamaLock "${pkgs.coreutils}/bin/touch /run/llama-gaming/lock"
    ++ lib.optional ppdHold "${ppdHoldStart}";
  customEnd = lib.optional llamaLock "${pkgs.coreutils}/bin/rm -f /run/llama-gaming/lock"
    ++ lib.optional ppdHold "${pkgs.systemd}/bin/systemctl --user stop gamemode-ppd-hold.service";
in
{
  # Feral GameMode
  # Conditionally enable based on systemSettings.gamemodeEnable
  # Configured to avoid AMDGPU conflicts on RDNA 4 (9700XT) by disabling GPU optimizations
  # LACT handles GPU management; gamemode does CPU governor, core pinning, ioprio, screensaver inhibit + hooks
  environment.systemPackages = lib.mkIf (systemSettings.gamemodeEnable == true) [ pkgs.gamemode ];

  # The upstream polkit actions (cpugovctl, procsysctl, …) default to allow_active=no and are granted
  # only by gamemode.rules to members of "gamemode"; the NixOS module creates the group but adds nobody.
  # Without this every pkexec from gamemoded is "Not authorized" (governor switch + split_lock_mitigate
  # failed on every game launch, measured on DESK 2026-11-22).
  users.users = lib.mkIf (systemSettings.gamemodeEnable == true) (lib.genAttrs
    ([ userSettings.username ] ++ map (u: u.name) (systemSettings.extraLoginUsers or [ ])) (_: { extraGroups = [ "gamemode" ]; }));

  programs.gamemode = lib.mkIf (systemSettings.gamemodeEnable == true) {
    enable = true;
    settings = {
      general = {
        # Primary goal: prevent screensaver during fullscreen games
        inhibit_screensaver = 1;
      }
      # With split_lock_detect=off (below) the split_lock_mitigate sysctl has no effect, so skip the
      # two pkexec calls per game (7800X3D on DESK has no split_lock_detect at all, 2026-11-22).
      // lib.optionalAttrs (systemSettings.gpuType == "amd") { disable_splitlock = 0; };
      # No [gpu] section on purpose: LACT owns the GPU (undervolt), gamemode must not touch it.
      # An empty apply_gpu_optimisations is the silent off; any other value ("reject") is also off
      # but logs a warning on every start (AINF-442, 2026-10-22).
      # Process and I/O priority optimizations are enabled by default (safe)
    }
    # [custom] start/end are lists: gamemode appends every start= line (also those of the HM
    # ~/.config/gamemode.ini, swayidle) and the module renders lists as duplicate keys.
    // lib.optionalAttrs (customStart != [ ] || customEnd != [ ]) {
      custom = { start = customStart; end = customEnd; };
    };
  };

  # gamemoded parses the ini with inih (INI_MAX_LINE 200 incl. \r\n\0): a longer line is cut at 199
  # bytes SILENTLY (only "Failed to parse config file" in its log). A 328-byte systemd-run start= line
  # was cut inside a store path on 2026-11-22, so long commands go into writeShellScript wrappers.
  assertions = lib.mkIf (systemSettings.gamemodeEnable == true) (map (line: {
    assertion = builtins.stringLength line <= 196;
    message = "gamemode.nix: [custom] line longer than inih's 196-byte limit, wrap it in writeShellScript: ${line}";
  }) ((map (c: "start=${c}") customStart) ++ (map (c: "end=${c}") customEnd)));

  # gamemoded reads /etc/gamemode.ini ONCE, at start. Without this the daemon
  # keeps whatever config it had when the session began, so a deploy that adds
  # or changes a hook appears to do nothing until the next reboot — and it fails
  # silently, which is how the llama-lock hook above went unnoticed. Observed
  # 2026-09-01: a daemon up since Aug 27 ignored a freshly written [custom]
  # section until it was restarted by hand.
  # The binary is a trigger too: the drop-in resets ExecStart to the stable /run/wrappers/bin/gamemoded,
  # so a new gamemode store path left the EFFECTIVE unit unchanged and the activation never restarted the
  # daemon. Its pkexec helpers then ran from the OLD store path, which the polkit policy (exec.path = the
  # NEW path) no longer matches: every game launch fell back to org.freedesktop.policykit.exec and showed
  # a password prompt (DESK, daemon from 2026-11-27 under linger, measured 2026-11-30).
  # A deploy that changes it during a game restarts gamemoded mid-game: SIGTERM runs the end hooks
  # (gamemode 1.8.2 sigint_handler → context_leave), so the llama lock is lifted while the game still runs.
  # security.wrappers.gamemoded exists only with programs.gamemode.enableRenice (default true).
  # mkIf on the whole attrset: a mkIf on restartTriggers alone still defined an empty gamemoded unit
  # ("has no ExecStart … Refusing" on X13, gamemode off).
  systemd.user.services = lib.mkIf (systemSettings.gamemodeEnable == true) {
    gamemoded.restartTriggers =
      [ config.environment.etc."gamemode.ini".source config.security.wrappers.gamemoded.source ];
  };

  # AMD GPU gaming optimizations
  boot.kernelParams = lib.mkIf (systemSettings.gpuType == "amd") [
    "split_lock_detect=off"  # Prevent kernel from penalizing Wine/Proton split-lock instructions (RDNA 4)
  ];
}
