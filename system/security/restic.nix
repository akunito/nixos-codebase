{ lib, utils, userSettings, systemSettings, pkgs, authorizedKeys ? [], ... }:

let
  minH = systemSettings.homeBackupMinIntervalHours or null;
  extraUsers = systemSettings.homeBackupExtraUsers or [ ];
  ageMetric = systemSettings.homeBackupAgeMetricEnable or false;
  rest = systemSettings.homeBackupRestEnable or false;
  # A stamp exists in laptop mode (guard) and whenever the age metric reads it.
  stamped = minH != null || ageMetric;
  restEnv = login: [ "BACKUP_REST_URL=${systemSettings.homeBackupRestUrl}" "BACKUP_REST_USER=${toString login}" ];
  mainExec = if rest
    then lib.replaceStrings [ "--target nfs" ] [ "--target rest" ] systemSettings.homeBackupExecStart
    else systemSettings.homeBackupExecStart;
  # Stamp only, no guard: desktops (OnCalendar + Persistent) with the age metric on.
  mkStamped = unit: stateDir: exec: pkgs.writeShellScript "${lib.replaceStrings [ "_" ] [ "-" ] unit}-stamped" ''
      ${exec}
      rc=$?
      [ "$rc" -eq 0 ] && ${pkgs.coreutils}/bin/touch /var/lib/${stateDir}/${unit}.last-success
      exit $rc
    '';
  wrapExec = unit: stateDir: exec:
    if minH != null then "${mkGuarded unit stateDir exec}"
    else if ageMetric then "${mkStamped unit stateDir exec}"
    else exec;
  # AINF-631: unit|user|stamp per job, read by backup-age-metrics (no restic key needed).
  ageJobs = [ "home_backup|${systemSettings.homeBackupUser}|/var/lib/backup-manager/home_backup.last-success" ]
    ++ map (u: "home_backup_${u.user}|${u.user}|/var/lib/backup-manager-${u.user}/home_backup_${u.user}.last-success") extraUsers;
  textfileDir = "/var/lib/prometheus-node-exporter/textfile";
  # Two metric families, each written as one block (the text format wants a family's samples together).
  # A job without a stamp gets a "missing since" time instead, so a job that never succeeded still alerts.
  ageMetricsScript = pkgs.writeShellApplication {
    name = "backup-age-metrics";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      out=$1; state=$2; shift 2
      dir=$(dirname "$out")
      if [ ! -d "$dir" ]; then echo "no textfile dir $dir, nothing written"; exit 0; fi
      ok=""; missing=""
      for e in "$@"; do
        IFS='|' read -r unit user stamp <<<"$e"
        miss="$state/$unit.missing-since"
        if ts=$(stat -c %Y -- "$stamp" 2>/dev/null); then
          rm -f -- "$miss"
          ok+="workstation_backup_last_success_timestamp_seconds{unit=\"$unit\",user=\"$user\"} $ts"$'\n'
        else
          [ -e "$miss" ] || touch -- "$miss"
          missing+="workstation_backup_stamp_missing_since_timestamp_seconds{unit=\"$unit\",user=\"$user\"} $(stat -c %Y -- "$miss")"$'\n'
        fi
      done
      tmp=$(mktemp "$out.XXXXXX")
      trap 'rm -f -- "$tmp"' EXIT
      {
        echo "# HELP workstation_backup_last_success_timestamp_seconds mtime of the job's .last-success stamp (touched on exit 0 only)"
        echo "# TYPE workstation_backup_last_success_timestamp_seconds gauge"
        printf '%s' "$ok"
        echo "# HELP workstation_backup_stamp_missing_since_timestamp_seconds When this exporter first found no stamp for the job"
        echo "# TYPE workstation_backup_stamp_missing_since_timestamp_seconds gauge"
        printf '%s' "$missing"
      } > "$tmp"
      chmod 0644 "$tmp"
      mv -f -- "$tmp" "$out"
      trap - EXIT
    '';
  };
  # Laptop mode (AINF-481): the timer retries while the machine is up, so the run itself must
  # know when the last one landed. Stamp = /var/lib/<stateDir>/<unit>.last-success,
  # touched only on exit 0 (75 = skipped, target unavailable, leaves it alone).
  mkGuarded = unit: stateDir: exec: pkgs.writeShellScript "${lib.replaceStrings [ "_" ] [ "-" ] unit}-guarded" ''
      stamp=/var/lib/${stateDir}/${unit}.last-success
      if [ -f "$stamp" ]; then
        age=$(( $(${pkgs.coreutils}/bin/date +%s) - $(${pkgs.coreutils}/bin/stat -c %Y "$stamp") ))
        if [ "$age" -lt $((${toString minH} * 3600)) ]; then
          echo "${unit}: last success $((age / 3600)) h ago (< ${toString minH} h), nothing to do"
          exit 0
        fi
      fi
      ${exec}
      rc=$?
      [ "$rc" -eq 0 ] && ${pkgs.coreutils}/bin/touch "$stamp"
      exit $rc
    '';
  mkTimer = description: {
    inherit description;
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = systemSettings.homeBackupOnCalendar; # Every 6 hours
      Persistent = true;
    } // lib.optionalAttrs ((systemSettings.homeBackupRetryEvery or null) != null) {
      # Laptop mode: a run shortly after boot, then one every <RetryEvery> of uptime until the
      # guarded script finds a fresh stamp (monotonic clock — suspended time does not count).
      OnBootSec = "15min";
      OnUnitInactiveSec = systemSettings.homeBackupRetryEvery;
    };
  };
  # Script to export backup metrics for Prometheus textfile collector
  backupMetricsScript = pkgs.writeShellScript "backup-metrics" ''
    set -e
    TEXTFILE_DIR="/var/lib/prometheus-node-exporter/textfile"
    METRICS_FILE="$TEXTFILE_DIR/backup.prom"
    TEMP_FILE="$TEXTFILE_DIR/backup.prom.tmp"
    HOSTNAME=$(hostname)

    # Ensure directory exists
    mkdir -p "$TEXTFILE_DIR"

    # Initialize metrics file
    echo "# HELP backup_last_success_timestamp Unix timestamp of last successful backup" > "$TEMP_FILE"
    echo "# TYPE backup_last_success_timestamp gauge" >> "$TEMP_FILE"
    echo "# HELP backup_age_seconds Seconds since last successful backup" >> "$TEMP_FILE"
    echo "# TYPE backup_age_seconds gauge" >> "$TEMP_FILE"
    echo "# HELP backup_snapshots_total Total number of snapshots in repository" >> "$TEMP_FILE"
    echo "# TYPE backup_snapshots_total gauge" >> "$TEMP_FILE"
    echo "# HELP backup_repository_healthy Whether the repository is accessible (1=yes, 0=no)" >> "$TEMP_FILE"
    echo "# TYPE backup_repository_healthy gauge" >> "$TEMP_FILE"

    export RESTIC_PASSWORD_FILE="${systemSettings.backupMonitoringPasswordFile or "/home/${userSettings.username}/myScripts/restic.key"}"
    NOW=$(date +%s)

    # Function to check a repository
    check_repo() {
      local repo_path="$1"
      local repo_label="$2"

      if [ ! -d "$repo_path" ]; then
        echo "backup_last_success_timestamp{repo=\"$repo_label\"} 0" >> "$TEMP_FILE"
        echo "backup_age_seconds{repo=\"$repo_label\"} 999999999" >> "$TEMP_FILE"
        echo "backup_snapshots_total{repo=\"$repo_label\"} 0" >> "$TEMP_FILE"
        echo "backup_repository_healthy{repo=\"$repo_label\"} 0" >> "$TEMP_FILE"
        return
      fi

      export RESTIC_REPOSITORY="$repo_path"

      # Try to get snapshots info
      if SNAPSHOTS=$(/run/wrappers/bin/restic snapshots --json 2>/dev/null); then
        SNAPSHOT_COUNT=$(echo "$SNAPSHOTS" | ${pkgs.jq}/bin/jq 'length')
        LAST_BACKUP=$(echo "$SNAPSHOTS" | ${pkgs.jq}/bin/jq -r 'sort_by(.time) | last | .time // empty')

        if [ -n "$LAST_BACKUP" ]; then
          LAST_TIMESTAMP=$(date -d "$LAST_BACKUP" +%s 2>/dev/null || echo "0")
          AGE_SECONDS=$((NOW - LAST_TIMESTAMP))

          echo "backup_last_success_timestamp{repo=\"$repo_label\"} $LAST_TIMESTAMP" >> "$TEMP_FILE"
          echo "backup_age_seconds{repo=\"$repo_label\"} $AGE_SECONDS" >> "$TEMP_FILE"
        else
          echo "backup_last_success_timestamp{repo=\"$repo_label\"} 0" >> "$TEMP_FILE"
          echo "backup_age_seconds{repo=\"$repo_label\"} 999999999" >> "$TEMP_FILE"
        fi

        echo "backup_snapshots_total{repo=\"$repo_label\"} $SNAPSHOT_COUNT" >> "$TEMP_FILE"
        echo "backup_repository_healthy{repo=\"$repo_label\"} 1" >> "$TEMP_FILE"
      else
        echo "backup_last_success_timestamp{repo=\"$repo_label\"} 0" >> "$TEMP_FILE"
        echo "backup_age_seconds{repo=\"$repo_label\"} 999999999" >> "$TEMP_FILE"
        echo "backup_snapshots_total{repo=\"$repo_label\"} 0" >> "$TEMP_FILE"
        echo "backup_repository_healthy{repo=\"$repo_label\"} 0" >> "$TEMP_FILE"
      fi
    }

    # Check NFS-based repos if NFS is mounted
    if mountpoint -q /mnt/NFS_Backups 2>/dev/null; then
      check_repo "/mnt/NFS_Backups/$HOSTNAME/home.restic" "home_nfs"
    fi

    # Check legacy repo (fallback to systemSettings or default)
    check_repo "${systemSettings.backupMonitoringRepo or "/mnt/DATA_4TB/backups/NixOS_homelab/Home.restic/"}" "home_legacy"

    # Atomically move temp file to final location
    mv "$TEMP_FILE" "$METRICS_FILE"
  '';

  # AINF-617: one more job per extra login user, as that user, on that user's home, key and repo
  # (~/myScripts/restic.key 0600 in a 0700 home; repo <NFS>/<hostname>/<repo>). It runs the plain
  # restic binary: the cap_dac_read_search wrapper is 0700 owned by userSettings.username, and the
  # user owns everything it backs up. Script from the store, not a checkout: the owner's checkout
  # sits in a 0700 home this user cannot read — so a fix to scripts/backup-manager.sh reaches this
  # job only after a rebuild (home_backup reads the checkout and gets it on the next pull). Same
  # schedule and laptop guard as home_backup.
  # StateDirectory must differ per user: systemd chowns it to User=, a shared one would take
  # home_backup's stamp dir away from the owner.
  extraUserServices = lib.mkIf (systemSettings.homeBackupEnable == true) (lib.listToAttrs (map (u: let
    exec = "${pkgs.bash}/bin/bash ${../../scripts/backup-manager.sh} --auto --target ${if rest then "rest" else "nfs"} --job home";
    stateDir = "backup-manager-${u.user}";
  in lib.nameValuePair "home_backup_${u.user}" {
    description = "${systemSettings.homeBackupDescription} (${u.user})";
    serviceConfig = {
      Type = "simple";
      ExecStart = wrapExec "home_backup_${u.user}" stateDir exec;
      User = u.user;
      Environment = [
        "PATH=/run/current-system/sw/bin:/usr/bin:/bin"
        "BACKUP_RESTIC_BIN=/run/current-system/sw/bin/restic"
        "BACKUP_HOME_REPO=${u.repo or "home-${u.user}.restic"}"
      ] ++ lib.optionals rest (restEnv (u.restLogin or ""));
      SuccessExitStatus = "75";
    } // lib.optionalAttrs stamped { StateDirectory = stateDir; };
    after = [ "network-online.target" ] ++ lib.optionals (systemSettings.nfsClientEnable or false)
      (map (m: "${utils.escapeSystemdPath m.where}.mount") (systemSettings.nfsMounts or [ ]));
    wants = [ "network-online.target" ];
  }) extraUsers));
  extraUserTimers = lib.mkIf (systemSettings.homeBackupEnable == true) (lib.listToAttrs (map (u:
    lib.nameValuePair "home_backup_${u.user}" (mkTimer "${systemSettings.homeBackupTimerDescription} (${u.user})")) extraUsers));
in
lib.mkMerge [ {
  # ====================== Wrappers ======================
  # Wrapper for restic
  security.wrappers.restic = lib.mkIf (systemSettings.resticWrapper == true) {
    # 26.11's ensure-wrapper-integrity check fails the system build on a non-store source (was /run/current-system/sw/bin/restic).
    source = lib.getExe pkgs.restic;
    owner = userSettings.username; # Sets the owner of the restic binary (see below u=rwx)
    group = "wheel";
    permissions = "u=rwx,g=,o=";
    capabilities = "cap_dac_read_search=+ep";
  };

  # ====================== Local Backup settings ======================
  # Systemd service to execute sh script
  # Main user | Every 6 hours | Script includes wrapper for restic (config on sudo.nix)
  systemd.services.home_backup = lib.mkIf (systemSettings.homeBackupEnable == true) {
    description = systemSettings.homeBackupDescription;
    serviceConfig = {
      Type = "simple";
      ExecStart = wrapExec "home_backup" "backup-manager" mainExec;
      User = systemSettings.homeBackupUser;
      # resticWrapper = false (AINF-609 DESK_A): plain restic, since the script defaults to the wrapper path
      # (backup-manager.sh RESTIC_BIN). The job reads only its own user's $HOME, so it needs no capability.
      Environment = let
        base = if rest
          then [ "PATH=/run/current-system/sw/bin:/usr/bin:/bin" ] ++ restEnv systemSettings.homeBackupRestLogin
          else "PATH=/run/current-system/sw/bin:/usr/bin:/bin";
      in if systemSettings.resticWrapper == true then base
        else lib.toList base ++ [ "BACKUP_RESTIC_BIN=/run/current-system/sw/bin/restic" ];
      # 75 = EX_TEMPFAIL from backup-manager.sh: target NFS/NAS unreachable, run skipped (not a failure).
      SuccessExitStatus = "75";
    } // lib.optionalAttrs stamped { StateDirectory = "backup-manager"; };
    # Catch-up runs (Persistent timer) fire at resume; give the network a chance first.
    # After the NFS mount units (ordering only): at shutdown restic gets SIGTERM while the share is still mounted
    # and the server reachable, instead of hanging in NFS I/O after the unmount/tailscaled stop (YOGA 2026-11-22).
    after = [ "network-online.target" ] ++ lib.optionals (systemSettings.nfsClientEnable or false)
      (map (m: "${utils.escapeSystemdPath m.where}.mount") (systemSettings.nfsMounts or [ ]));
    wants = [ "network-online.target" ];
    # Chain to the next backup stage on success — but only when the profile
    # actually asked for it. homeBackupCallNextEnabled existed yet was never
    # consulted here, so profiles that set it to false still inherited the
    # default OnSuccess=[ "remote_backup.service" ] and every successful run
    # ended with "Failed to enqueue OnSuccess=remote_backup.service job,
    # ignoring: Unit remote_backup.service not found."
    unitConfig = lib.mkIf (systemSettings.homeBackupCallNextEnabled or false) {
      OnSuccess = systemSettings.homeBackupCallNext;
    };
  };
  systemd.timers.home_backup = lib.mkIf (systemSettings.homeBackupEnable == true) (mkTimer systemSettings.homeBackupTimerDescription);
  # Hooked on the sleep targets, not powerManagement.resumeCommands: X13 has powerManagement.enable
  # = false, so post-resume.service does not exist there (seen 2026-10-23).
  systemd.services.home-backup-resume-kick = lib.mkIf (systemSettings.homeBackupEnable == true && (systemSettings.homeBackupRetryEvery or null) != null) {
    description = "Start home_backup after resume (laptop mode)";
    wantedBy = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" "suspend-then-hibernate.target" ];
    after = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" "suspend-then-hibernate.target" ];
    serviceConfig = { Type = "oneshot"; ExecStart = "${pkgs.systemd}/bin/systemctl start --no-block home_backup.service${lib.concatMapStrings (u: " home_backup_${u.user}.service") extraUsers}"; };
  };



  # ====================== Remote Backup settings ======================
  # Systemd service to run after home_backup
  systemd.services.remote_backup = lib.mkIf (systemSettings.remoteBackupEnable == true) {
    description = systemSettings.remoteBackupDescription;
    serviceConfig = {
      Type = "simple";
      ExecStart = systemSettings.remoteBackupExecStart;
      User = systemSettings.remoteBackupUser;
      Environment = "PATH=/run/current-system/sw/bin:/usr/bin:/bin";
    };
  };

  # ====================== Backup Monitoring ======================
  # Export backup metrics for Prometheus textfile collector
  systemd.services.backup-metrics = lib.mkIf (systemSettings.backupMonitoringEnable or false) {
    description = "Export backup metrics for Prometheus";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${backupMetricsScript}";
      User = userSettings.username;
    };
  };

  systemd.timers.backup-metrics = lib.mkIf (systemSettings.backupMonitoringEnable or false) {
    description = "Timer for backup metrics export";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = systemSettings.backupMonitoringOnCalendar or "hourly";
      Persistent = true;
    };
  };

  # ====================== Backup age metric (AINF-631) ======================
  # Root because the textfile dir is root:wheel 0775 (the stamps themselves are world-readable).
  systemd.services.backup-age-metrics = lib.mkIf (systemSettings.homeBackupEnable == true && ageMetric) {
    description = "Export home_backup* last-success stamps for Prometheus";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${ageMetricsScript}/bin/backup-age-metrics ${textfileDir}/workstation_backup.prom /var/lib/backup-age-metrics ${lib.escapeShellArgs ageJobs}";
      StateDirectory = "backup-age-metrics";
      ProtectSystem = "strict";
      ReadWritePaths = [ "-${textfileDir}" ];
      ProtectHome = true;
      PrivateNetwork = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      RestrictAddressFamilies = "AF_UNIX";
    };
  };
  systemd.timers.backup-age-metrics = lib.mkIf (systemSettings.homeBackupEnable == true && ageMetric) {
    description = "Export home_backup* last-success stamps every 10 min";
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "2min"; OnUnitActiveSec = "10min"; };
  };
  # Feature turned off on a host that still runs a node exporter: drop the last file, or its frozen
  # timestamp keeps WorkstationBackupStale firing for ever. Gated on the exporter flags so hosts that
  # never had it (NAS, VPS, DESK_W11) get no rule.
  systemd.tmpfiles.rules = lib.mkIf (!(systemSettings.homeBackupEnable == true && ageMetric)
    && ((systemSettings.prometheusWorkstationExporterEnable or false) || (systemSettings.prometheusExporterEnable or false))) [
    "r ${textfileDir}/workstation_backup.prom"
  ];

  assertions = [ {
    # backup-metrics calls /run/wrappers/bin/restic by path
    assertion = !((systemSettings.backupMonitoringEnable or false) && systemSettings.resticWrapper != true);
    message = "backupMonitoringEnable needs resticWrapper (backup-metrics runs /run/wrappers/bin/restic)";
  } ] ++ lib.optionals (systemSettings.homeBackupEnable == true && rest) ([
    {
      assertion = systemSettings.homeBackupRestLogin != null;
      message = "homeBackupRestEnable needs homeBackupRestLogin (the rest-server login of the main job)";
    }
    {
      assertion = lib.hasInfix "--target nfs" systemSettings.homeBackupExecStart;
      message = "homeBackupRestEnable rewrites '--target nfs' in homeBackupExecStart, which has none: ${systemSettings.homeBackupExecStart}";
    }
  ] ++ map (u: {
    assertion = (u.restLogin or null) != null;
    message = "homeBackupRestEnable: homeBackupExtraUsers entry ${u.user} needs restLogin";
  }) extraUsers);

} {
  systemd.services = extraUserServices;
  systemd.timers = extraUserTimers;
} ]
