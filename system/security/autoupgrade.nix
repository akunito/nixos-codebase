{ pkgs, systemSettings, lib, inputs, ... }:

{
  # ====================== Auto System Update ======================
  systemd.services.autoSystemUpdate = lib.mkIf (systemSettings.autoSystemUpdateEnable == true) (let
    minH = systemSettings.autoSystemUpdateMinIntervalHours or null;
    scriptDir = "/home/${systemSettings.autoUserUpdateUser}/.dotfiles";
    restartDocker = if systemSettings.autoUpgradeRestartDocker or false then "true" else "false";
    plain = "${systemSettings.autoSystemUpdateExecStart} ${scriptDir} ${restartDocker}";
    # Laptop mode: the timer retries while the machine is up; skip while the last success is fresh.
    guarded = pkgs.writeShellScript "auto-system-update-guarded" ''
      stamp=/var/lib/autoupgrade/autoSystemUpdate.last-success
      if [ -f "$stamp" ]; then
        age=$(( $(${pkgs.coreutils}/bin/date +%s) - $(${pkgs.coreutils}/bin/stat -c %Y "$stamp") ))
        if [ "$age" -lt $((${toString minH} * 3600)) ]; then
          echo "autoSystemUpdate: last success $((age / 3600)) h ago (< ${toString minH} h), nothing to do"
          exit 0
        fi
      fi
      ${plain}
      rc=$?
      [ "$rc" -eq 0 ] && ${pkgs.coreutils}/bin/touch "$stamp"
      exit $rc
    '';
  in {
    description = systemSettings.autoSystemUpdateDescription;
    # Don't let switch-to-configuration kill/restart this unit mid-rebuild.
    # Without these flags, the running service is stopped+restarted by its
    # own nixos-rebuild, causing OnSuccess to fire prematurely and (with
    # nixos-rebuild-ng 25.11+) a fatal "transient unit already loaded"
    # collision on the restarted second invocation.
    restartIfChanged = false;
    stopIfChanged    = false;
    reloadIfChanged  = false;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = if minH != null then "${guarded}" else plain;
      User = systemSettings.autoSystemUpdateUser;
      # git first: on secrets-free machines (DESK_A, LAPTOP_A) git is only in the
      # user's home-manager profile, so /run/current-system/sw/bin has none and the
      # safe.directory step silently failed -> nix refused the aga-owned flake as root.
      Environment = [
        "PATH=${pkgs.git}/bin:/run/current-system/sw/bin:/usr/bin:/bin"
        "HOME=/root"
      ];
      StandardOutput = "journal";
      StandardError = "journal";
      # Background maintenance must never starve an interactive session. Without
      # this the weekly update's compile jobs compete on equal footing with the
      # desktop and the machine becomes unusable for hours (LAPTOP_A, 2026-08-22).
      # These only bite under contention — an idle machine still builds full speed.
      Nice = 19;
      CPUWeight = 20;
      IOWeight = 20;
      IOSchedulingClass = "idle";
    } // lib.optionalAttrs (minH != null) { StateDirectory = "autoupgrade"; };
    unitConfig = {
      OnSuccess = systemSettings.autoSystemUpdateCallNext;
      OnFailure = lib.mkIf (systemSettings.notificationOnFailureEnable or false) "notify-failure@autoSystemUpdate.service";
    } // lib.optionalAttrs ((systemSettings.autoSystemUpdateRetryEvery or null) != null) {
      # Laptop mode: a rebuild at resume on battery would drain it — the retry waits for AC.
      ConditionACPower = true;
    };
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
  });

  systemd.timers.autoSystemUpdate = lib.mkIf (systemSettings.autoSystemUpdateEnable == true) {
    description = systemSettings.autoSystemUpdateTimerDescription;
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = systemSettings.autoSystemUpdateOnCalendar;
      Persistent = true;
      RandomizedDelaySec = "30min";
    } // lib.optionalAttrs ((systemSettings.autoSystemUpdateRetryEvery or null) != null) {
      OnBootSec = "20min";
      OnUnitInactiveSec = systemSettings.autoSystemUpdateRetryEvery;
    };
  };
  # Hooked on the sleep targets, not powerManagement.resumeCommands: X13 has powerManagement.enable
  # = false, so post-resume.service does not exist there (seen 2026-10-23).
  systemd.services.auto-system-update-resume-kick = lib.mkIf (systemSettings.autoSystemUpdateEnable == true && (systemSettings.autoSystemUpdateRetryEvery or null) != null) {
    description = "Start autoSystemUpdate after resume (laptop mode)";
    wantedBy = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" "suspend-then-hibernate.target" ];
    after = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" "suspend-then-hibernate.target" ];
    serviceConfig = { Type = "oneshot"; ExecStart = "${pkgs.systemd}/bin/systemctl start --no-block autoSystemUpdate.service"; };
  };

  # ====================== Auto User Update (Home-Manager) ======================
  systemd.services.autoUserUpdate = lib.mkIf (systemSettings.autoUserUpdateEnable == true) {
    description = systemSettings.autoUserUpdateDescription;
    # Same rationale as autoSystemUpdate: keep switch-to-configuration from
    # disturbing the running update.
    restartIfChanged = false;
    stopIfChanged    = false;
    reloadIfChanged  = false;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = let
        scriptDir = "/home/${systemSettings.autoUserUpdateUser}/.dotfiles";
        hmBranch = systemSettings.autoUserUpdateBranch or "master";
      in "${systemSettings.autoUserUpdateExecStart} ${scriptDir} ${hmBranch}";
      User = systemSettings.autoUserUpdateUser;
      Environment = "PATH=/run/current-system/sw/bin:/usr/bin:/bin";
      StandardOutput = "journal";
      StandardError = "journal";
      # Background maintenance must never starve an interactive session. Without
      # this the weekly update's compile jobs compete on equal footing with the
      # desktop and the machine becomes unusable for hours (LAPTOP_A, 2026-08-22).
      # These only bite under contention — an idle machine still builds full speed.
      Nice = 19;
      CPUWeight = 20;
      IOWeight = 20;
      IOSchedulingClass = "idle";
    };
    unitConfig = {
      OnFailure = lib.mkIf (systemSettings.notificationOnFailureEnable or false) "notify-failure@autoUserUpdate.service";
    };
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
  };
}
