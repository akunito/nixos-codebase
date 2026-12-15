# AINF-629: restic rest-server on the NAS for workstation backups, replacing the all_squash NFS share.
# --private-repos: login L only reaches /L/... ; --append-only: clients can add but never delete
# or rewrite (lock files excepted, so `restic unlock` still works). Retention therefore runs HERE
# (restic-rest-prune), on the repo files directly, with a per-repo key that lives only on the NAS.
#
# Own units instead of nixpkgs services.restic.server: that module creates the restic user with
# createHome = true and a tmpfiles `f <dataDir>/.htpasswd` rule. Both run at boot before the
# encrypted pools are mounted and would write onto the bare /mnt/ssdpool mountpoint
# (see the "switch unmounted all pools" incident, 2026-11-04).
#
# Hand-made on the NAS, never in the repo: the htpasswd file (bcrypt, `htpasswd -B`) and the
# prune keys. Migration steps + key handling: Plane AINF-629.
# Verified in rest-server 0.15.0 source: append-only refuses every DELETE except objectType "locks"
# (repo/repo.go), and --private-repos answers 401 when the first URL path element is not the login
# (handlers.go).
{ config, lib, pkgs, utils, systemSettings, ... }:

let
  listen = systemSettings.resticRestServerListen;
  dataDir = systemSettings.resticRestServerDataDir;
  htpasswd = systemSettings.resticRestServerHtpasswdFile;
  keyDir = systemSettings.resticRestServerPruneKeyDir;
  pruneRepos = systemSettings.resticRestServerPruneRepos;
  textfileDir = "/var/lib/prometheus-node-exporter/textfile";
  # Credential id per repo: "<login>--<repo>" (no "/" allowed in a credential name).
  credId = r: "${r.login}--${r.repo}";

  hardening = {
    CapabilityBoundingSet = "";
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    NoNewPrivileges = true;
    PrivateDevices = true;
    PrivateTmp = true;
    ProtectClock = true;
    ProtectControlGroups = true;
    ProtectHome = true;
    ProtectHostname = true;
    ProtectKernelLogs = true;
    ProtectKernelModules = true;
    ProtectKernelTunables = true;
    ProtectProc = "invisible";
    ProtectSystem = "strict";
    ReadWritePaths = [ dataDir ];
    RemoveIPC = true;
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    SystemCallArchitectures = "native";
    SystemCallFilter = "@system-service";
    UMask = "0027";
  };

  # The mount gate is an ExecStartPre, ordered after the mount unit but NOT Requires= on it
  # (no RequiresMountsFor). Measured 2026-12-01 with transient user units on systemd 260.5:
  #  - a failing ExecStartPre under the default start limit: three client connects -> service
  #    start-limit-hit -> socket "failed/service-start-limit-hit", still failed after the gate
  #    opened (needs a manual restart);
  #  - a failing Requires= dependency: socket "failed" at once;
  #  - Restart=on-failure + backoff + StartLimitIntervalSec=0: socket stays active, service
  #    retries (2 s rising to RestartMaxDelaySec) and serves on its own once the gate opens.
  # It also refuses a dataset missing from fstab, which RequiresMountsFor would not see.
  requireMount = "${pkgs.util-linux}/bin/mountpoint -q ${dataDir}";
  mountUnit = "${utils.escapeSystemdPath dataDir}.mount";

  pruneScript = pkgs.writeShellScript "restic-rest-prune" ''
    set -u
    PATH=${lib.makeBinPath [ pkgs.restic pkgs.coreutils pkgs.gnugrep pkgs.gawk ]}
    prom="$STATE_DIRECTORY/prune.prom"
    tmp="$STATE_DIRECTORY/prune.prom.tmp"
    now=$(date +%s)
    failed=0
    ok_lines=""; ts_lines=""
    for entry in ${lib.concatMapStringsSep " " (r: lib.escapeShellArg "${credId r}|${r.login}/${r.repo}") pruneRepos}; do
      id=''${entry%%|*}; rel=''${entry#*|}
      export RESTIC_REPOSITORY="${dataDir}/$rel" RESTIC_PASSWORD_FILE="$CREDENTIALS_DIRECTORY/$id"
      prev=$(grep -F "restic_rest_prune_last_success_timestamp_seconds{repo=\"$rel\"}" "$prom" 2>/dev/null | awk '{print $2}')
      if [ ! -f "$RESTIC_REPOSITORY/config" ]; then
        echo "$rel: no repository yet, skipped"
        continue
      fi
      restic unlock --cache-dir "$CACHE_DIRECTORY" >/dev/null 2>&1 || true
      # --retry-lock: a client backup may hold its lock at the scheduled time.
      if restic forget ${systemSettings.resticRestServerPruneRetention} --prune --retry-lock 30m --cache-dir "$CACHE_DIRECTORY"; then
        ok=1; ts=$now
      else
        echo "$rel: forget --prune FAILED" >&2
        ok=0; ts=''${prev:-0}; failed=1
      fi
      ok_lines="$ok_lines"$'\n'"restic_rest_prune_last_run_ok{repo=\"$rel\"} $ok"
      ts_lines="$ts_lines"$'\n'"restic_rest_prune_last_success_timestamp_seconds{repo=\"$rel\"} $ts"
    done
    {
      echo "# invocation ''${INVOCATION_ID:-none}"
      echo "# HELP restic_rest_prune_last_run_ok 1 when the last NAS-side forget --prune of the repo succeeded"
      echo "# TYPE restic_rest_prune_last_run_ok gauge"
      [ -n "$ok_lines" ] && printf '%s\n' "''${ok_lines#$'\n'}"
      echo "# HELP restic_rest_prune_last_success_timestamp_seconds Unix time of the last successful NAS-side prune"
      echo "# TYPE restic_rest_prune_last_success_timestamp_seconds gauge"
      [ -n "$ts_lines" ] && printf '%s\n' "''${ts_lines#$'\n'}"
    } > "$tmp"
    mv -f "$tmp" "$prom" || exit 1
    exit $failed
  '';

  # Runs as root (ExecStopPost "+"): the textfile dir is root:wheel 0775, the prune runs as restic.
  # ExecStopPost also runs when ExecStartPre failed, credentials could not be loaded or the run was
  # killed (measured 2026-12-01, systemd 260.5 user manager: a missing LoadCredential file still runs
  # ExecStopPost, "+" or not). prune.prom counts as this run's only if it carries this invocation's
  # INVOCATION_ID (shared by ExecStart and ExecStopPost, checked the same day); otherwise it still
  # holds an older run's ok=1, so every repo is published as ok=0 with its last success carried forward.
  # ResticRestPruneStale only fires once a series exists (a repo that never published stays silent), and a NAS
  # asleep > 8 days may alert once before its catch-up prune.
  publishMetrics = pkgs.writeShellScript "restic-rest-prune-publish" ''
    PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep pkgs.gawk ]}
    set -eu
    st=$1; out=$2/restic_rest_prune.prom   # args so scripts/tests/backup-manager-rest-test.sh can run it
    [ -d "$2" ] || exit 0
    if grep -qxF "# invocation ''${INVOCATION_ID:-unset}" "$st/prune.prom" 2>/dev/null; then
      install -m 0644 "$st/prune.prom" "$out.tmp"
    else
      echo "prune did not run to the end (result ''${SERVICE_RESULT:-unknown}): publishing ok=0 for every repo"
      {
        echo "# HELP restic_rest_prune_last_run_ok 1 when the last NAS-side forget --prune of the repo succeeded"
        echo "# TYPE restic_rest_prune_last_run_ok gauge"
        for rel in ${lib.concatMapStringsSep " " (r: lib.escapeShellArg "${r.login}/${r.repo}") pruneRepos}; do
          echo "restic_rest_prune_last_run_ok{repo=\"$rel\"} 0"
        done
        echo "# HELP restic_rest_prune_last_success_timestamp_seconds Unix time of the last successful NAS-side prune"
        echo "# TYPE restic_rest_prune_last_success_timestamp_seconds gauge"
        for rel in ${lib.concatMapStringsSep " " (r: lib.escapeShellArg "${r.login}/${r.repo}") pruneRepos}; do
          ts=$(grep -F "restic_rest_prune_last_success_timestamp_seconds{repo=\"$rel\"}" "$st/prune.prom" 2>/dev/null | awk '{print $2}')
          echo "restic_rest_prune_last_success_timestamp_seconds{repo=\"$rel\"} ''${ts:-0}"
        done
      } > "$out.tmp"
      chmod 0644 "$out.tmp"
    fi
    mv -f "$out.tmp" "$out"
  '';
in
lib.mkIf (systemSettings.resticRestServerEnable or false) {
  assertions = [
    {
      # Tailnet only: a wildcard or LAN address would put the server on bond0/enp too.
      assertion = lib.hasPrefix "100.64." listen;
      message = "resticRestServerListen must be the NAS tailnet address (100.64.x.y:port), got ${listen}";
    }
    {
      assertion = !(lib.hasPrefix "/var/lib/restic-rest-server" dataDir) && dataDir != "/mnt/ssdpool/workstation_backups"
        && !(lib.hasPrefix "/mnt/ssdpool/workstation_backups/" dataDir);
      message = "resticRestServerDataDir must be its own dataset, outside the NFS-exported workstation_backups";
    }
  ];

  users.users.restic = {
    isSystemUser = true;
    group = "restic";
    uid = config.ids.uids.restic; # static: the repo files on ZFS outlive a reinstall
    home = "/var/empty";
  };
  users.groups.restic.gid = config.ids.uids.restic;

  systemd.sockets.restic-rest-server = {
    description = "restic rest-server socket (tailnet only)";
    wantedBy = [ "sockets.target" ];
    listenStreams = [ listen ];
    # FreeBind: the socket binds 100.64.0.1 at boot, before tailscaled has configured it.
    socketConfig.FreeBind = true;
  };

  systemd.services.restic-rest-server = {
    description = "restic rest-server (append-only, private repos)";
    requires = [ "restic-rest-server.socket" ];
    after = [ "restic-rest-server.socket" mountUnit ];
    # Self-healing when a client connects before the pools are mounted (see requireMount above).
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig = hardening // {
      Type = "simple";
      Restart = "on-failure";
      RestartSec = "10s";
      RestartSteps = 6;
      RestartMaxDelaySec = "5min";
      User = "restic";
      Group = "restic";
      # Copied in at start: an htpasswd change needs `systemctl restart restic-rest-server`.
      LoadCredential = [ "htpasswd:${htpasswd}" ];
      ExecStartPre = requireMount;
      ExecStart = lib.escapeShellArgs ([
        "${pkgs.restic-rest-server}/bin/rest-server"
        "--path" dataDir
        "--htpasswd-file" "%d/htpasswd"
        "--append-only"
        "--private-repos"
      ] ++ systemSettings.resticRestServerExtraFlags);
      # The listening socket comes from systemd; the server itself needs no network.
      PrivateNetwork = true;
      PrivateUsers = true;
      RestrictAddressFamilies = "none";
    };
  };

  systemd.services.restic-rest-prune = lib.mkIf (pruneRepos != [ ]) {
    description = "restic forget --prune of the rest-server repos (NAS side, append-only clients)";
    # Ordering only, like the server: a failed dependency would skip ExecStopPost and leave ok=1 published.
    after = [ mountUnit ];
    serviceConfig = hardening // {
      Type = "oneshot";
      User = "restic";
      Group = "restic";
      # Keys: root-only files in keyDir; systemd hands the service a private copy.
      LoadCredential = map (r: "${credId r}:${keyDir}/${credId r}.key") pruneRepos;
      StateDirectory = "restic-rest-prune";
      CacheDirectory = "restic-rest-prune";
      ExecStartPre = requireMount;
      # A hung prune (lock wait aside, --retry-lock is 30m) must end, so ExecStopPost publishes ok=0.
      TimeoutStartSec = "4h";
      ExecStart = pruneScript;
      ExecStopPost = "+${publishMetrics} /var/lib/restic-rest-prune ${textfileDir}";
      PrivateNetwork = true;
      RestrictAddressFamilies = "AF_UNIX";
      Nice = 10;
      IOSchedulingClass = "idle";
    };
  };

  systemd.timers.restic-rest-prune = lib.mkIf (pruneRepos != [ ]) {
    description = "Weekly NAS-side prune of the rest-server repos";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = systemSettings.resticRestServerPruneOnCalendar;
      Persistent = true; # a run missed while the NAS slept fires at resume (16:00)
      RandomizedDelaySec = "10min";
    };
  };
}
