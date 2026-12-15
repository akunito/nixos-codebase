# autoSystemDeploy — a node deploys origin/main on its own once the build farm has built it
# (AINF-505 phase 3). Replaces the retired autoSystemUpdate (which bumped a local lock nobody
# committed). Script: scripts/autoSystemDeploy.sh; smoke suite + rollback: scripts/post-deploy-check.sh.
#
# Auth: a per-host read-only deploy key (generated here, public half in /run/dotfiles-deploy, registered
# on the Gitea repo by hand/API). Timing: servers Friday afternoon after the farm's weekly commit
# (NAS 16:30, VPS 17:00); laptops Friday evening, then retry every few hours while on AC (OnUnitInactiveSec + resume kick)
# but deploy only when main's flake.lock moved or the last deploy is > autoSystemDeployMinAgeDays old.
# The unit is never restarted by its own switch (restartIfChanged = false), like autoupgrade.nix.
{ config, lib, pkgs, systemSettings, ... }:
let
  enabled = systemSettings.autoSystemDeployEnable or false;
  user = systemSettings.autoSystemDeployUser or "akunito";
  scriptDir = "/home/${user}/.dotfiles";
  # What root runs, from the store and not from that checkout, which the user owns (AINF-675). One directory: the scripts look for each other beside
  # themselves, and a path interpolated alone would be a file of its own in /nix/store.
  scripts = lib.fileset.toSource {
    root = ../../scripts;
    fileset = lib.fileset.unions (map (f: ../../scripts + "/${f}") [
      "autoSystemDeploy.sh" "autoSystemDeploy-recheck.sh" "post-deploy-check.sh" "warm-binary-caches.sh" "render-secret-files.py"
      "lock-phase.py" "reboot-signal.sh"
    ]);
  };
  postDeployCheck = pkgs.writeShellScriptBin "post-deploy-check" "cd / && exec ${pkgs.bash}/bin/bash ${scripts}/post-deploy-check.sh \"$@\"";
  flags = systemSettings.autoSystemDeployInstallFlags or "";
  retry = systemSettings.autoSystemDeployRetryEvery or null;
  keyDir = "/var/lib/dotfiles-deploy";
  # extraLoginUsers that name their HM-only profile: their home-manager is redeployed with the owner's (step 5b)
  extraHomes = builtins.filter (u: (u.hmProfile or null) != null) (systemSettings.extraLoginUsers or [ ]);
  lockGate = systemSettings.autoSystemDeployLockGate or "off";
  recheckAfter = systemSettings.autoSystemDeployRecheckAfterHours or null;
  recheckWindow = systemSettings.autoSystemDeployRecheckWindow or null;
  # Pre-deploy snapshots (AINF-637 plan §6): the stateful services whose data a rollback cannot take back, read from
  # their own modules so a moved database follows. vaultwarden's DB name is the one in its DATABASE_URL (system/app/vaultwarden.nix).
  sv = config.services;
  snapshotPg = lib.optional (sv.gitea.enable && sv.gitea.database.type == "postgres") "gitea:${sv.gitea.database.name}"
    ++ lib.optional (sv.vaultwarden.enable && sv.vaultwarden.dbBackend == "postgresql") "vaultwarden:vaultwarden";
  snapshotSqlite = lib.optional (sv.headscale.enable && lib.hasPrefix "sqlite" sv.headscale.settings.database.type) "headscale:${sv.headscale.settings.database.sqlite.path}"
    ++ lib.optional (sv.grafana.enable && (sv.grafana.settings.database.type or "sqlite3") == "sqlite3") "grafana:${sv.grafana.settings.database.path}";
  # ":enc" = fscrypt home (AINF-628): step 5b defers the activation while it is locked instead of failing
  fscryptHomes = import ./fscrypt-home-lib.nix { inherit pkgs systemSettings; };
  # Shared by the scheduled unit and the forced one (AINF-509 "deploy now").
  unitBase = {
    restartIfChanged = false;
    stopIfChanged = false;
    reloadIfChanged = false;
    after = [ "network-online.target" "dotfiles-deploy-keygen.service" ];
    # wants keygen too: on YOGA the new timer fired during the very switch that created the unit (OnBootSec long
    # past) and ran before the keygen oneshot — "no deploy key" (2026-10-24). With wants, both share the transaction.
    wants = [ "network-online.target" "dotfiles-deploy-keygen.service" ];
    # nixos-rebuild / nixos-generate-config / tailscale / docker live in the system profile, which systemd's
    # default unit PATH does not include (measured 2026-10-24: "nixos-rebuild: command not found" on the first run).
    # git-crypt: an unlocked checkout runs its smudge filter on reset; on X13 it is only in the HM profile ("smudge filter git-crypt failed", 127).
    # sqlite: the pre-deploy snapshot of headscale/grafana (not in the VPS system profile, 2026-12-03)
    # These pkgs.* are the closure that STARTED the deploy and stay so after its switch. Nothing that loads PAM (runuser, su,
    # sudo) may come from them: across a glibc bump it dlopens the new /etc/pam.d's modules and fails (VPS 2026-12-14). The
    # scripts take runuser from /run/current-system/sw/bin (autoSystemDeploy.sh ru/as_owner, post-deploy-check.sh RUNUSER,
    # autoSystemDeploy-recheck.sh RU).
    path = [ pkgs.git pkgs.git-crypt pkgs.openssh pkgs.coreutils pkgs.curl pkgs.python3 pkgs.util-linux pkgs.gnugrep pkgs.gawk pkgs.iptables pkgs.sqlite config.nix.package "/run/current-system/sw" ];
    environment = {
      HOME = "/root";
      AUTODEPLOY_OWNER = user;
      # UTF-8 character semantics for ${"$"}{n:0:1500} (the note cut) and the → in the notes, whatever /etc/locale.conf says
      LANG = "C.UTF-8";
      LC_ALL = "C.UTF-8";
      AUTODEPLOY_REQUIRE_FARM = if (systemSettings.autoSystemDeployRequireFarm or true) then "1" else "0";
      AUTODEPLOY_LAPTOP = if retry != null then "1" else "0";
      AUTODEPLOY_MIN_AGE_DAYS = toString (systemSettings.autoSystemDeployMinAgeDays or 6);
      # AINF-637 staged lock rollout (docs/akunito/plans/lock-rollout.md §3.3): off | log (decision logged) | enforce (holds)
      AUTODEPLOY_LOCK_GATE = lockGate;
      AUTODEPLOY_DROP_SOURCES = if (systemSettings.nixStoreSourceSweepEnable or false) then "1" else "0";
      AUTODEPLOY_LOCK_AFTER = lib.concatStringsSep " " (systemSettings.autoSystemDeployLockAfter or [ ]);
      AUTODEPLOY_LOCK_MIN_AGE_HOURS = toString (systemSettings.autoSystemDeployLockMinAgeHours or 0);
      AUTODEPLOY_SNAPSHOT_PG = lib.concatStringsSep " " snapshotPg;
      AUTODEPLOY_SNAPSHOT_SQLITE = lib.concatStringsSep " " snapshotSqlite;
      AUTODEPLOY_REBOOT_NOTE = if (systemSettings.rebootNoticeEnable or false) then "1" else "0"; # AINF-637 phase 5
    } // lib.optionalAttrs ((systemSettings.autoSystemDeployFarmProfile or null) != null) {
      AUTODEPLOY_FARM_PROFILE = systemSettings.autoSystemDeployFarmProfile;
    } // lib.optionalAttrs (extraHomes != [ ]) {
      AUTODEPLOY_EXTRA_HOMES = lib.concatMapStringsSep " " (u: "${u.name}:${u.hmProfile}${lib.optionalString (fscryptHomes.isEnc u.name) ":enc"}") extraHomes;
    };
  };
  serviceBase = {
    Type = "oneshot";
    ExecStart = "${pkgs.bash}/bin/bash ${scripts}/autoSystemDeploy.sh ${scriptDir} \"${flags}\"";
    TimeoutStartSec = "3h";
    # exit 75 = skipped on purpose (local work, farm not ready, cooldown, another deploy): not a failure
    SuccessExitStatus = "75";
  };
  onFailure = lib.mkIf (systemSettings.notificationOnFailureEnable or false) "notify-failure@%n.service";
  # `sudo dotfiles-deploy-now [--redeploy] [--no-farm] [--dry-run] [--accept-lock SHA]`: forced run as a unit (an ssh drop
  # does not kill a half-done switch), journal followed until it ends, exit = the script's own status (via now.rc) 0
  # ok/skip-same-rev, 75 skipped (reason in the output), 1 failed/rolled back. Parameters reach the unit only through a
  # root-written env file with fixed keys; argv is never copied into it unchecked (the lock is 8-40 lowercase hex digits).
  # --accept-lock (AINF-637 plan §3.3): this node takes main's lock past an enforcing lock gate; logged + Telegram.
  deployNow = pkgs.writeShellScriptBin "dotfiles-deploy-now" ''
    set -u
    [ "$(id -u)" = 0 ] || exec sudo "$0" "$@"
    export PATH=/run/wrappers/bin:/run/current-system/sw/bin # sudo keeps the caller's
    cd /
    usage="usage: dotfiles-deploy-now [--redeploy] [--no-farm] [--dry-run] [--accept-lock SHA]"
    redeploy=0 farm=1 mode="" accept=""
    while [ $# -gt 0 ]; do case "$1" in
      --redeploy) redeploy=1 ;; --no-farm) farm=0 ;; --dry-run) mode=dry-run ;;
      --accept-lock) accept=''${2:-}; shift
        case "$accept" in *[!0-9a-f]*|"") echo "$usage (SHA = 8-40 hex digits of main's flake.lock blob)"; exit 2 ;; esac
        [ "''${#accept}" -ge 8 ] && [ "''${#accept}" -le 40 ] || { echo "$usage (SHA = 8-40 hex digits of main's flake.lock blob)"; exit 2; } ;;
      *) echo "$usage"; exit 2 ;;
    esac; shift; done
    for u in autoSystemDeploy.service autoSystemDeploy-now.service; do
      if systemctl is-active --quiet "$u" || [ "$(systemctl show -p ActiveState --value "$u")" = activating ]; then
        echo "$u is already running — wait for it (journalctl -fu $u)"; exit 75
      fi
    done
    install -d -m 0700 /run/auto-deploy
    rm -f /run/auto-deploy/now.rc
    printf 'AUTODEPLOY_REDEPLOY=%s\nAUTODEPLOY_MODE=%s\nAUTODEPLOY_BY=%s\nAUTODEPLOY_RC_FILE=/run/auto-deploy/now.rc\n' "$redeploy" "$mode" "''${SUDO_USER:-root}" > /run/auto-deploy/now.env
    [ "$farm" = 0 ] && echo AUTODEPLOY_REQUIRE_FARM=0 >> /run/auto-deploy/now.env
    [ -n "$accept" ] && echo "AUTODEPLOY_ACCEPT_LOCK=$accept" >> /run/auto-deploy/now.env
    since=$(date '+%F %T')
    systemctl start autoSystemDeploy-now.service & start=$!
    # runuser's pam_unix session lines (one pair per git call as the owner) drown the log
    journalctl -f -o cat -u autoSystemDeploy-now.service --since "$since" > >(grep --line-buffered -v 'pam_unix(runuser:session)') & jf=$!
    wait "$start"
    # the switch may re-exec systemd ("restarting systemd") → `systemctl start` dies with "D-Bus connection
    # terminated while waiting for jobs" while the unit keeps running (VPS 2026-10-26: reported FAILED, gen 437 green)
    while s=$(systemctl show -p ActiveState --value autoSystemDeploy-now.service 2>/dev/null); [ "$s" = activating ] || [ "$s" = active ] || [ "$s" = deactivating ]; do sleep 2; done
    sleep 1; kill "$jf" 2>/dev/null; wait "$jf" 2>/dev/null
    # ExecMainStatus is reset to 0 once the oneshot is inactive: the script writes its own exit code
    rc=$(cat /run/auto-deploy/now.rc 2>/dev/null || echo 1)
    rm -f /run/auto-deploy/now.env /run/auto-deploy/now.rc
    case "$rc" in 0) echo "dotfiles-deploy-now: done (0)" ;; 75) echo "dotfiles-deploy-now: SKIPPED (75) — reason above" ;; *) echo "dotfiles-deploy-now: FAILED ($rc) — see above / Telegram" ;; esac
    exit "''${rc:-1}"
  '';
in
lib.mkIf enabled {
  assertions = [{
    assertion = builtins.elem lockGate [ "off" "log" "enforce" ];
    message = "autoSystemDeployLockGate must be off, log or enforce (got ${lockGate})";
  } {
    assertion = recheckWindow == null || (builtins.match "([01][0-9]|2[0-3]):[0-5][0-9]-([01][0-9]|2[0-3]):[0-5][0-9]" recheckWindow != null
      && builtins.elemAt (lib.splitString "-" recheckWindow) 0 <= builtins.elemAt (lib.splitString "-" recheckWindow) 1);
    message = "autoSystemDeployRecheckWindow must be null or \"HH:MM-HH:MM\" on one day (got ${toString recheckWindow})";
  }];
  systemd.tmpfiles.rules = [
    # keyDir is created by the keygen unit itself: a tmpfiles line with the user's name as GROUP
    # silently did nothing on the VPS/NAS (primary group is `users`), and ssh-keygen failed with
    # "No such file or directory" (2026-10-24).
    "d /run/dotfiles-deploy 0755 root root -"
    "d /var/lib/auto-deploy 0755 root root -"
  ];

  systemd.services.dotfiles-deploy-keygen = {
    description = "Per-host read-only deploy key for the dotfiles origin";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-tmpfiles-setup.service" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; TimeoutStartSec = 60; };
    path = [ pkgs.openssh pkgs.coreutils pkgs.util-linux ];
    # The directory is the user's (git runs as them): in it, only as them.
    script = ''
      install -d -m 0750 -o ${user} -g root ${keyDir}
      as_user() { runuser -u ${user} -- "$@"; }
      if ! as_user test -s ${keyDir}/id_ed25519; then
        as_user ssh-keygen -q -t ed25519 -N "" -C "dotfiles-deploy@${systemSettings.hostname}" -f ${keyDir}/id_ed25519
        as_user chmod 0400 ${keyDir}/id_ed25519
        echo "deploy key generated — register it on Gitea (repo akunito/my_nixos, READ-ONLY):"
      fi
      as_user timeout 5 head -c 1000 ${keyDir}/id_ed25519.pub > /run/dotfiles-deploy/key.pub
      chmod 0444 /run/dotfiles-deploy/key.pub
      cat /run/dotfiles-deploy/key.pub
    '';
  };

  systemd.services.autoSystemDeploy = unitBase // {
    description = "Deploy origin/main built by the farm (autoSystemDeploy)";
    serviceConfig = serviceBase // { Nice = 19; CPUWeight = 20; IOWeight = 20; IOSchedulingClass = "idle"; };
    unitConfig = { OnFailure = onFailure; } // lib.optionalAttrs (retry != null) { ConditionACPower = true; };
  };

  # Forced run for a human ("deploy now", AINF-509): same script, normal priority, no AC condition.
  systemd.services.autoSystemDeploy-now = unitBase // {
    description = "Deploy origin/main now (forced autoSystemDeploy, dotfiles-deploy-now)";
    environment = unitBase.environment // { AUTODEPLOY_FORCE = "1"; };
    serviceConfig = serviceBase // { EnvironmentFile = "-/run/auto-deploy/now.env"; };
    unitConfig.OnFailure = onFailure;
  };

  # Second pass (AINF-637 plan §3.4): hourly, acts only once the lock has been "deployed" for recheckAfter hours. :40, away
  # from the :00 dumps; not Persistent (a run missed while the NAS slept is just the next hour's).
  systemd.services.autoSystemDeploy-recheck = lib.mkIf (recheckAfter != null) {
    description = "Second pass of the lock rollout: re-run the smoke suite on the deployed lock";
    restartIfChanged = false;
    stopIfChanged = false;
    reloadIfChanged = false;
    path = unitBase.path;
    environment = {
      HOME = "/root";
      AUTODEPLOY_OWNER = user;
      # UTF-8 character semantics for ${"$"}{n:0:1500} (the note cut) and the → in the notes, whatever /etc/locale.conf says
      LANG = "C.UTF-8";
      LC_ALL = "C.UTF-8";
      AUTODEPLOY_RECHECK_AFTER_HOURS = toString recheckAfter;
      AUTODEPLOY_RECHECK_WINDOW = if recheckWindow == null then "" else recheckWindow;
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.bash}/bin/bash ${scripts}/autoSystemDeploy-recheck.sh ${scriptDir}";
      TimeoutStartSec = "45min";
      Nice = 10;
    };
    unitConfig.OnFailure = onFailure;
  };
  systemd.timers.autoSystemDeploy-recheck = lib.mkIf (recheckAfter != null) {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*-*-* *:40:00"; RandomizedDelaySec = "5min"; Persistent = false; };
  };

  systemd.timers.autoSystemDeploy = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = systemSettings.autoSystemDeployOnCalendar or "Fri *-*-* 15:00:00";
      Persistent = true;
      RandomizedDelaySec = "5min";
    } // lib.optionalAttrs (retry != null) { OnBootSec = "20min"; OnUnitInactiveSec = retry; };
  };

  systemd.services.auto-deploy-resume-kick = lib.mkIf (retry != null) {
    description = "Start autoSystemDeploy after resume (laptop mode)";
    wantedBy = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" "suspend-then-hibernate.target" ];
    after = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" "suspend-then-hibernate.target" ];
    serviceConfig = { Type = "oneshot"; ExecStart = "${pkgs.systemd}/bin/systemctl start --no-block autoSystemDeploy.service"; };
  };

  # Plugging in also starts a run: a laptop woken on battery hits ConditionACPower, and the next trigger was otherwise
  # 3 h of awake time later (YOGA 2026-11-08: resumes at 17:02/17:27 on battery skipped; on AC by 17:40, nothing ran until the next resume). Any non-battery
  # supply, like ConditionACPower (USB-C chargers show up as type USB). An already running unit just absorbs the start.
  services.udev.extraRules = lib.mkIf (retry != null) ''
    ACTION=="change", SUBSYSTEM=="power_supply", ATTR{type}!="Battery", ATTR{online}=="1", RUN+="${pkgs.systemd}/bin/systemctl start --no-block autoSystemDeploy.service"
  '';
  environment.pathsToLink = [ "/share/dotfiles-deploy" ];
  environment.systemPackages = [
    deployNow
    (pkgs.writeShellScriptBin "dotfiles-deploy-pubkey" "cat /run/dotfiles-deploy/key.pub 2>/dev/null || echo 'no key yet'")
    postDeployCheck
    # for the deploy that brings this system: its own smoke suite (autoSystemDeploy.sh, suite_of)
    (pkgs.runCommand "dotfiles-deploy-suite" { } "mkdir -p $out/share/dotfiles-deploy; ln -s ${scripts}/post-deploy-check.sh $out/share/dotfiles-deploy/")
  ];
}
