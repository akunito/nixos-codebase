# Nix build farm on VPS_PROD (AINF-505 phase 1: build-only).
#
# Every push to the dotfiles origin (Gitea, loopback on this host) is built here for every profile
# in nixBuildFarmProfiles; harmonia (nix-binary-cache.nix) then serves the closures, so a node's
# install.sh is downloads instead of compiles (measured 2026-10-23/24: pre-building on DESK turned
# the VPS/NAS 26.05 deploys into 1003/1 and 816/3 cache hits vs cache.nixos.org).
#
# Design (docs/akunito/plans/nix-build-farm-vps-v2.md, -v3-gitea.md):
# - dedicated system user nix-farm with its own read-only Gitea deploy key (generated here, never
#   leaves the host; registered in Gitea by hand/API) and a copy of the git-crypt key so the flake
#   evaluates with the real secrets;
# - poll timer (git ls-remote over loopback) → build the new head: --cores N --max-jobs 1 under
#   nice/ionice; nix-daemon does the actual building, so the unit's CPUQuota only caps evaluation;
# - gcroots per profile+rev under /var/lib/nix-farm/gcroots (last nixBuildFarmKeepRevs kept), status
#   JSON per profile, textfile metrics nix_farm_*, Telegram on failures (infra-notify);
# - keep-derivations = false on this host + deletion of the /nix/store copy of the DECRYPTED tree
#   after each run: a flake eval copies the source into the store (0444, servable by harmonia).
# Weekly lock bump: nix-farm-weekly (commit with nixBuildFarmCommit); staged rollout record, collector and revert (AINF-637):
# nix-farm-rollout (nixBuildFarmRolloutRings, nixBuildFarmRevert, nixBuildFarmRolloutAlerts).
{ config, lib, pkgs, systemSettings, ... }:
let
  enabled = systemSettings.nixBuildFarmEnable or false;
  user = "nix-farm";
  home = "/var/lib/nix-farm";
  profiles = lib.concatStringsSep " " (systemSettings.nixBuildFarmProfiles or [ ]);
  repo = systemSettings.nixBuildFarmRepo or "ssh://git@gitea.local.akunito.com:2223/akunito/my_nixos.git";
  gitCryptKeySource = systemSettings.nixBuildFarmGitCryptKeySource or "/home/akunito/.git-crypt/dotfiles-key";
  script = pkgs.writeShellApplication {
    name = "nix-farm";
    runtimeInputs = with pkgs; [ git git-crypt openssh coreutils gawk gnused findutils python3 util-linux config.nix.package ];
    text = builtins.readFile ../../scripts/nix-farm.sh;
  };
  env = {
    FARM_HOME = home;
    FARM_USER = user;
    FARM_REPO = repo;
    FARM_BRANCH = systemSettings.nixBuildFarmBranch or "main";
    FARM_PROFILES = profiles;
    FARM_CORES = toString (systemSettings.nixBuildFarmCores or 4);
    FARM_MAX_JOBS = toString (systemSettings.nixBuildFarmMaxJobs or 1);
    FARM_KEEP_REVS = toString (systemSettings.nixBuildFarmKeepRevs or 3);
    FARM_MIN_FREE_GB = toString (systemSettings.nixBuildFarmMinFreeGB or 50);
    FARM_GITCRYPT_KEY = "${home}/git-crypt.key";
    FARM_PROM_DIR = "/var/lib/prometheus-node-exporter/textfile";
    FARM_UPDATE_INPUTS = lib.concatStringsSep " " (systemSettings.nixBuildFarmUpdateInputs or [ ]);
    FARM_COMMIT = if (systemSettings.nixBuildFarmCommit or false) then "1" else "0";
    FARM_ROLLOUT_RINGS = lib.concatStringsSep " " rings;
    FARM_ROLLOUT_GATE_RINGS = lib.concatStringsSep " " (systemSettings.nixBuildFarmRolloutGateRings or [ ]);
    # AINF-706: a ring's phase counts only from its own node_exporter scrape (nix-farm.sh INSTANCES)
    FARM_ROLLOUT_INSTANCES = lib.concatStringsSep " " (lib.mapAttrsToList (p: i: "${p}=${i}") ringInstances);
    # AINF-637 phase 7: automatic revert of the bot's weekly lock when a ring fails; Telegram on done / rolling > 48 h
    FARM_REVERT = if (systemSettings.nixBuildFarmRevert or false) then "1" else "0";
    FARM_ROLLOUT_ALERTS = if (systemSettings.nixBuildFarmRolloutAlerts or false) then "1" else "0";
  };
  rings = systemSettings.nixBuildFarmRolloutRings or [ ];
  ringInstances = systemSettings.nixBuildFarmRolloutInstances or { };
  # grafana.nix names the jobs "<target name>_node" and the VPS's own exporter "monitoring" / "monitoring_node"
  scrapedInstances = [ "monitoring" ] ++ map (t: t.name) (systemSettings.prometheusRemoteTargets or [ ]);
  pushKey = "${home}/.ssh/push_" + "ed25519";
  cli = pkgs.writeShellScriptBin "nix-farm" (lib.concatStringsSep "\n" (lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg v}") env) + "\nexec ${script}/bin/nix-farm \"$@\"");
in
lib.mkIf enabled {
  # AINF-706: an unmapped ring would never count (fail closed, the rollout stalls silently until the 54 h line); a mapping
  # to a renamed or missing scrape target would do the same. Caught at eval instead.
  assertions = map (p: {
    assertion = ringInstances ? ${p} && builtins.elem ringInstances.${p} scrapedInstances
      && builtins.match "[A-Za-z0-9_]+" ringInstances.${p} != null;
    message = "nixBuildFarmRolloutInstances.${p}: every nixBuildFarmRolloutRings profile needs the Prometheus instance of its own node_exporter (one of: ${lib.concatStringsSep ", " scrapedInstances})";
  }) rings;
  users.users.${user} = {
    isSystemUser = true;
    group = user;
    home = home;
    createHome = false;
    shell = pkgs.bash;
    description = "Nix build farm (AINF-505)";
  };
  users.groups.${user} = { };

  # Derivations of rooted outputs would otherwise keep the decrypted *-source path alive.
  nix.settings.keep-derivations = false;

  systemd.tmpfiles.rules = [
    "d ${home} 0750 ${user} ${user} -"
    "d ${home}/.ssh 0700 ${user} ${user} -"
    "d ${home}/gcroots 0755 ${user} ${user} -"
    "d ${home}/status 0755 ${user} ${user} -"
    "d ${home}/log 0750 ${user} ${user} -"
    # the farm writes nix_farm.prom next to host-health's files (root-owned dir, group-writable)
    "d /var/lib/prometheus-node-exporter/textfile 0775 root ${user} -"
    "d /run/nix-farm 0755 root root -" # public half of the deploy key, readable by admins (home is 0750)
  ];

  # One-time material: the deploy key (public half printed to the journal + ${home}/deploy-key.pub)
  # and a private copy of the git-crypt key. Root does the copy; nothing is generated inside a build.
  systemd.services.nix-farm-init = {
    description = "nix-farm: deploy key + git-crypt key";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-tmpfiles-setup.service" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    path = [ pkgs.openssh pkgs.coreutils pkgs.util-linux ];
    script = ''
      if [ ! -s ${home}/.ssh/id_ed25519 ]; then
        runuser -u ${user} -- ssh-keygen -q -t ed25519 -N "" -C "nix-farm@${systemSettings.hostname}" -f ${home}/.ssh/id_ed25519
        echo "nix-farm deploy key generated — register it in Gitea as a READ-ONLY deploy key of the dotfiles repo:"
      fi
      # phase 2: a second key, registered on the nix-farm Gitea USER (write; the branch protection limits
      # it to flake.lock). The read-only deploy key above stays for clones/polls.
      if [ ! -s ${pushKey} ]; then
        runuser -u ${user} -- ssh-keygen -q -t ed25519 -N "" -C "nix-farm-push@${systemSettings.hostname}" -f ${pushKey}
        echo "nix-farm PUSH key generated — register it on the Gitea user nix-farm (write):"
      fi
      install -m 0444 ${pushKey}.pub /run/nix-farm/push-key.pub
      cat ${pushKey}.pub
      install -o ${user} -g ${user} -m 0444 ${home}/.ssh/id_ed25519.pub ${home}/deploy-key.pub
      install -m 0444 ${home}/.ssh/id_ed25519.pub /run/nix-farm/deploy-key.pub
      cat ${home}/deploy-key.pub
      # /run is empty after a reboot and the farm republishes the index only at its next build or collector run (VPS: boot
      # 19:51, first poll 20:01; the gate fails closed meanwhile, phase-6 audit): publish the last one at once
      if [ -s ${home}/status/index.json ]; then
        install -m 0444 ${home}/status/index.json /run/nix-farm/index.json.tmp && mv -f /run/nix-farm/index.json.tmp /run/nix-farm/index.json
      fi
      if [ -s ${gitCryptKeySource} ]; then
        install -o ${user} -g ${user} -m 0400 ${gitCryptKeySource} ${home}/git-crypt.key
      else
        echo "WARNING: git-crypt key ${gitCryptKeySource} not found — the farm cannot evaluate the flake"
      fi
    '';
  };

  systemd.services.nix-farm-poll = {
    description = "nix-farm: build the fleet profiles at the new dotfiles head";
    after = [ "nix-farm-init.service" "network-online.target" "nix-daemon.service" ];
    wants = [ "network-online.target" ];
    # A lock bump changes this unit's path (nix, python3): the VPS's own switch must not stop a run in the middle
    # of a build or a push (AINF-637). The next timer start uses the new unit.
    restartIfChanged = false;
    stopIfChanged = false;
    environment = env;
    path = [ script pkgs.coreutils config.nix.package pkgs.systemd ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${script}/bin/nix-farm poll";
      Nice = 19;
      IOSchedulingClass = "idle";
      # evaluation only (builds run inside nix-daemon and are capped by --cores/--max-jobs)
      MemoryMax = systemSettings.nixBuildFarmMemoryMax or "12G";
      CPUQuota = "${toString ((systemSettings.nixBuildFarmCores or 4) * 100)}%";
      TimeoutStartSec = "6h";
    };
  };
  # Phase 2: weekly candidate lock (observation until nixBuildFarmCommit = true).
  systemd.services.nix-farm-weekly = {
    description = "nix-farm: weekly flake.lock bump (build every profile, commit when green)";
    after = [ "nix-farm-init.service" "network-online.target" "nix-daemon.service" ];
    wants = [ "network-online.target" ];
    # No Conflicts= here: it is symmetric, and the poll timer firing would STOP a running weekly
    # (measured 2026-10-24 12:10: "Session terminated, killing shell" one minute into the first run).
    # The script serialises the two instead with one flock (poll skips while it is held; weekly waits for it).
    restartIfChanged = false;
    stopIfChanged = false;
    environment = env;
    path = [ script pkgs.coreutils config.nix.package pkgs.systemd ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${script}/bin/nix-farm weekly";
      Nice = 19;
      IOSchedulingClass = "idle";
      MemoryMax = systemSettings.nixBuildFarmMemoryMax or "12G";
      CPUQuota = "${toString ((systemSettings.nixBuildFarmCores or 4) * 100)}%";
      TimeoutStartSec = "8h";
    };
  };
  systemd.timers.nix-farm-weekly = lib.mkIf (systemSettings.nixBuildFarmWeeklyEnable or false) {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = systemSettings.nixBuildFarmWeeklyCalendar or "Fri *-*-* 13:00:00";
      Persistent = true;
      RandomizedDelaySec = "2min";
      Unit = "nix-farm-weekly.service";
    };
  };

  # AINF-637 forced rollout (plan §4, scripts/lock-rollout on DESK): `sudo nix-farm-candidate-now [input…]` builds a
  # candidate lock for every profile like the weekly run and never commits it. A unit, so an ssh drop does not kill the build.
  systemd.services.nix-farm-candidate = {
    description = "nix-farm: candidate flake.lock for lock-rollout (build every profile, never commit)";
    after = [ "nix-farm-init.service" "network-online.target" "nix-daemon.service" ];
    wants = [ "network-online.target" ];
    restartIfChanged = false;
    stopIfChanged = false;
    environment = env;
    path = [ script pkgs.coreutils config.nix.package pkgs.systemd ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${script}/bin/nix-farm candidate";
      EnvironmentFile = "-/run/nix-farm-candidate/now.env";
      Nice = 10; # a human waits on it: not the weekly's idle class
      MemoryMax = systemSettings.nixBuildFarmMemoryMax or "12G";
      CPUQuota = "${toString ((systemSettings.nixBuildFarmCores or 4) * 100)}%";
      TimeoutStartSec = "8h";
    };
  };

  # AINF-637 rollout collector: ring phases (nixos_autodeploy_lock_phase) from this host's Prometheus into the rollout
  # record published in index.json. Root (Prometheus' loopback port is closed to the docker uid); takes the record's own
  # lock, never the farm flock, and never touches the checkout's worktree or refs. With nixBuildFarmRevert a failed gate ring
  # of the bot's weekly lock is reverted from a scratch bare clone that borrows the checkout's objects (--reference-if-able),
  # pushed with the nix-farm user's key (flake.lock only).
  systemd.services.nix-farm-rollout = lib.mkIf (rings != [ ]) {
    description = "nix-farm: collect the lock rollout rings into the rollout record";
    after = [ "nix-farm-init.service" "prometheus.service" ];
    restartIfChanged = false;
    stopIfChanged = false;
    environment = env;
    path = [ script pkgs.coreutils ];
    serviceConfig = { Type = "oneshot"; ExecStart = "${script}/bin/nix-farm rollout"; Nice = 10;
      # above the revert's bounded worst case (clone 4 min + 3 × (push + fetch) 2 min each = 16 min, nix-farm.sh revert_in)
      TimeoutStartSec = "20min"; };
  };
  systemd.timers.nix-farm-rollout = lib.mkIf (rings != [ ]) {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "5min"; OnUnitInactiveSec = "2min"; Unit = "nix-farm-rollout.service"; };
  };

  # Read-only status for consumers (waybar on DESK): the farm copies index.json to /run/nix-farm, which the
  # VPS profile serves as nginxLocalServices.farm = { rootPath = "/run/nix-farm"; } (farm.local/index.json).

  systemd.timers.nix-farm-poll = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10min";
      OnUnitInactiveSec = toString (systemSettings.nixBuildFarmPollSeconds or 60);
      RandomizedDelaySec = "5";
      Unit = "nix-farm-poll.service";
    };
  };

  environment.systemPackages = [
    # CLI with the unit's environment (`sudo nix-farm status|build REV|prune`); the raw script needs FARM_*.
    cli
    # `sudo nix-farm-candidate-now [input…]`: start nix-farm-candidate, follow its journal, exit with the script's code (0 green
    # candidate, 3 lock unchanged, 75 farm busy, else failed). `--lock` prints the last candidate's flake.lock. Inputs reach the
    # unit only through a root-written env file, each checked against a name pattern (dotfiles-deploy-now's pattern).
    (pkgs.writeShellScriptBin "nix-farm-candidate-now" ''
      set -u
      [ "$(id -u)" = 0 ] || exec sudo "$0" "$@"
      if [ "''${1:-}" = --lock ]; then exec ${cli}/bin/nix-farm candidate-lock; fi
      inputs=""
      for a in "$@"; do
        case "$a" in -*|*[!A-Za-z0-9_-]*) echo "usage: nix-farm-candidate-now [--lock] [flake-input …]"; exit 2 ;; esac
        inputs="$inputs $a"
      done
      if [ "$(systemctl show -p ActiveState --value nix-farm-candidate.service)" != inactive ] && [ "$(systemctl show -p ActiveState --value nix-farm-candidate.service)" != failed ]; then
        echo "nix-farm-candidate.service is already running — wait for it (journalctl -fu nix-farm-candidate)"; exit 75
      fi
      install -d -m 0700 /run/nix-farm-candidate
      rm -f /run/nix-farm-candidate/now.rc
      printf 'FARM_CANDIDATE_INPUTS="%s"\nFARM_RC_FILE=/run/nix-farm-candidate/now.rc\n' "''${inputs# }" > /run/nix-farm-candidate/now.env
      since=$(date '+%F %T')
      systemctl start nix-farm-candidate.service & start=$!
      # runuser's pam_unix session lines (one pair per git/nix call as the farm user) drown the log
      journalctl -f -o cat -u nix-farm-candidate.service --since "$since" > >(grep --line-buffered -v 'pam_unix(runuser:session)') & jf=$!
      wait "$start"
      while s=$(systemctl show -p ActiveState --value nix-farm-candidate.service 2>/dev/null); [ "$s" = activating ] || [ "$s" = active ] || [ "$s" = deactivating ]; do sleep 2; done
      sleep 1; kill "$jf" 2>/dev/null; wait "$jf" 2>/dev/null
      rc=$(cat /run/nix-farm-candidate/now.rc 2>/dev/null || echo 1)
      rm -f /run/nix-farm-candidate/now.env /run/nix-farm-candidate/now.rc
      echo "nix-farm-candidate-now: exit $rc"
      exit "''${rc:-1}"
    '')
    (pkgs.writeShellScriptBin "nix-farm-pubkey" "cat /run/nix-farm/deploy-key.pub 2>/dev/null || echo 'no deploy key yet — is nix-farm-init.service up?'")
  ];
}
