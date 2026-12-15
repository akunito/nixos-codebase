# Host health textfile metrics — the things node_exporter cannot see
#
# node_exporter's systemd collector only lists SYSTEM units, and on the NAS the
# exporter is a rootless-docker container that sees no systemd at all. So the
# facts the Infra Alerts bot and the alert rules care most about — is the
# rootful/rootless docker daemon up, which units are failed — come from this
# oneshot instead. It writes host_health.prom into the node_exporter textfile
# directory (bind-mounted into the container on the NAS, read natively on VPS).
#
# Metrics:
#   host_docker_daemon_up{mode="rootful"|"rootless"}   1/0 per configured daemon
#   host_systemd_unit_failed{name,scope="system"|"user"} 1 per failed unit
#   host_systemd_failed_units{scope}                    count
#   nixos_reboot_required{reason}, nixos_boot_pending{part}, nixos_reboot_state{…}  (rebootNoticeEnable,
#                                                       scripts/reboot-signal.sh; read by reboot-ticket on the VPS)
#
# Gated by systemSettings.prometheusHostHealthEnable (default false). Which
# docker daemons are probed follows virtualisation.docker.* so the metric never
# reports a daemon the host does not run.

{ config, lib, pkgs, systemSettings, userSettings, ... }:

let
  enabled = systemSettings.prometheusHostHealthEnable or false;
  rootful = config.virtualisation.docker.enable;
  rootless = config.virtualisation.docker.rootless.enable;
  # The rootless daemon and the user units live in this user's manager.
  username = userSettings.username;
  textfileDir = "/var/lib/prometheus-node-exporter/textfile";

  # AINF-622: identity, not address. "user fingerprint" for every key this host's sshd accepts through its
  # own NixOS config (users.users.*.openssh.authorizedKeys + the initrd unlock sshd, whose root logins land
  # in the same journal: NAS root from 192.168.8.99, 2026-11). A key that only lives in a home-dir
  # authorized_keys file is NOT in the set on purpose: an imperatively added key logging in is the signal.
  # Fingerprints computed at build time from the public keys; the build fails if ssh-keygen drops a line.
  unknownKeyEnable = systemSettings.sshUnknownKeyAlertEnable or false;
  initrdSsh = config.boot.initrd.network.ssh;
  keySets = lib.filter (e: e.keys != [ ] || e.files != [ ]) (
    lib.mapAttrsToList (user: u: {
      inherit user;
      keys = u.openssh.authorizedKeys.keys;
      files = u.openssh.authorizedKeys.keyFiles;
    }) config.users.users
    # Not gated on boot.initrd.network.enable: the NAS's systemd initrd runs ssh with it false.
    ++ lib.optional initrdSsh.enable {
      user = "root";
      keys = initrdSsh.authorizedKeys;
      files = initrdSsh.authorizedKeyFiles;
    });
  # unsafeDiscardStringContext: forced-command keys embed store paths; only the fingerprints are needed.
  knownKeys = pkgs.runCommand "sshd-known-keys" { nativeBuildInputs = [ pkgs.openssh ]; } (''
    touch $out
  '' + lib.concatMapStrings (e: let
    f = pkgs.writeText "keys-${e.user}"
      (builtins.unsafeDiscardStringContext (lib.concatStringsSep "\n" e.keys) + "\n");
  in ''
    cat ${lib.concatMapStringsSep " " (x: "${x}") ([ f ] ++ e.files)} > keys
    want=$(grep -cvE '^[[:space:]]*(#|$)' keys)
    ssh-keygen -lf keys | awk -v u=${lib.escapeShellArg e.user} '{ print u, $2 }' > fps
    got=$(wc -l < fps)
    [ "$want" = "$got" ] || { echo "${e.user}: $want key lines but $got fingerprints"; exit 1; }
    cat fps >> $out
  '') keySets);

  script = pkgs.writeShellScript "host-health-metrics" ''
    set -u
    OUT="${textfileDir}/host_health.prom"
    TMP="$OUT.tmp"
    UID_NUM=$(id -u ${username})
    # systemctl --user from root needs the target user's runtime dir + bus.
    userctl() {
      runuser -u ${username} -- env XDG_RUNTIME_DIR="/run/user/$UID_NUM" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$UID_NUM/bus" \
        systemctl --user "$@"
    }

    {
      echo "# HELP host_docker_daemon_up Docker daemon active (1) or not (0), per mode"
      echo "# TYPE host_docker_daemon_up gauge"
      ${lib.optionalString rootful ''
      if systemctl is-active --quiet docker.service; then v=1; else v=0; fi
      echo "host_docker_daemon_up{mode=\"rootful\"} $v"
      ''}
      ${lib.optionalString rootless ''
      if userctl is-active --quiet docker.service 2>/dev/null; then v=1; else v=0; fi
      echo "host_docker_daemon_up{mode=\"rootless\",user=\"${username}\"} $v"
      ''}

      # AINF-535: containers that FAILED (not merely stopped). cAdvisor drops the series of a stopped container,
      # so ContainerDown never fired when NPM/tinyauth exited with "mkdir … permission denied" for 11 h
      # (2026-11-04). Failed = docker recorded a start error, or a non-clean exit (not 0/137/143 = stop/kill)
      # under a restart policy. Unhealthy only while running: stopped containers keep a stale "unhealthy".
      echo "# HELP host_container_failed Container failed to start or crashed (1), per daemon mode"
      echo "# TYPE host_container_failed gauge"
      echo "# HELP host_container_unhealthy Running container whose healthcheck reports unhealthy (1)"
      echo "# TYPE host_container_unhealthy gauge"
      echo "# HELP host_container_failed_count Failed containers per daemon mode"
      echo "# TYPE host_container_failed_count gauge"
      # One docker round trip per daemon; the rootless one needs a single runuser (each one logs pam lines).
      FMT='{{slice .Name 1}}|{{.HostConfig.RestartPolicy.Name}}|{{.State.Status}}|{{.State.ExitCode}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}|{{.State.Error}}'
      ctr_eval() { # $1 = mode; stdin = inspect lines
        mode=$1; nf=0
        while IFS='|' read -r name pol status code health err; do
          [ -z "$name" ] && continue
          if [ -n "$err" ] || { [ "$pol" != "no" ] && [ "$status" = "exited" ] && [ "$code" != 0 ] && [ "$code" != 137 ] && [ "$code" != 143 ]; }; then
            echo "host_container_failed{mode=\"$mode\",name=\"$name\"} 1"; nf=$((nf + 1))
          fi
          if [ "$status" = running ] && [ "$health" = unhealthy ]; then
            echo "host_container_unhealthy{mode=\"$mode\",name=\"$name\"} 1"
          fi
        done
        echo "host_container_failed_count{mode=\"$mode\"} $nf"
      }
      ${lib.optionalString rootful ''
      D="${config.virtualisation.docker.package}/bin/docker -H unix:///run/docker.sock"
      # shellcheck disable=SC2086
      ids=$($D ps -aq 2>/dev/null) && { [ -z "$ids" ] || $D inspect --format "$FMT" $ids 2>/dev/null; } | ctr_eval rootful
      ''}
      ${lib.optionalString rootless ''
      runuser -u ${username} -- env FMT="$FMT" XDG_RUNTIME_DIR="/run/user/$UID_NUM" \
        DOCKER_HOST="unix:///run/user/$UID_NUM/docker.sock" D=${config.virtualisation.docker.package}/bin/docker \
        ${pkgs.runtimeShell} -c 'ids=$("$D" ps -aq 2>/dev/null) || exit 0; [ -z "$ids" ] || "$D" inspect --format "$FMT" $ids 2>/dev/null' \
        | ctr_eval rootless
      ''}

      echo "# HELP host_systemd_unit_failed Unit is in failed state (system or user manager)"
      echo "# TYPE host_systemd_unit_failed gauge"
      echo "# HELP host_systemd_failed_units Number of failed units per manager scope"
      echo "# TYPE host_systemd_failed_units gauge"
      n=0
      while read -r unit _; do
        [ -z "$unit" ] && continue
        echo "host_systemd_unit_failed{name=\"$unit\",scope=\"system\"} 1"
        n=$((n + 1))
      done < <(systemctl --failed --plain --no-legend 2>/dev/null)
      echo "host_systemd_failed_units{scope=\"system\"} $n"

      n=0
      while read -r unit _; do
        [ -z "$unit" ] && continue
        echo "host_systemd_unit_failed{name=\"$unit\",scope=\"user\",user=\"${username}\"} 1"
        n=$((n + 1))
      done < <(userctl --failed --plain --no-legend 2>/dev/null)
      echo "host_systemd_failed_units{scope=\"user\",user=\"${username}\"} $n"

      # --- intrusion signals (AINF-498): the only copies were local logs nobody alerted on ---
      ${lib.optionalString config.services.fail2ban.enable ''
      echo "# HELP f2b_banned Currently banned IPs per fail2ban jail"
      echo "# TYPE f2b_banned gauge"
      echo "# HELP f2b_banned_total IPs banned by fail2ban since the jail started"
      echo "# TYPE f2b_banned_total counter"
      for jail in $(${pkgs.fail2ban}/bin/fail2ban-client status 2>/dev/null | sed -n 's/.*Jail list:[[:space:]]*//p' | tr ',' ' '); do
        st=$(${pkgs.fail2ban}/bin/fail2ban-client status "$jail" 2>/dev/null)
        cur=$(printf '%s\n' "$st" | sed -n 's/.*Currently banned:[[:space:]]*//p' | head -1)
        tot=$(printf '%s\n' "$st" | sed -n 's/.*Total banned:[[:space:]]*//p' | head -1)
        echo "f2b_banned{jail=\"$jail\"} ''${cur:-0}"
        echo "f2b_banned_total{jail=\"$jail\"} ''${tot:-0}"
      done
      # Measured 2026-10-23 23:38: after a reboot fail2ban re-applies its persisted bans ("Restore Ban"),
      # "Total banned" restarts from 0 and increase() over the counter reads 15 fresh bans → false
      # Fail2banBan + Fail2banBanWave. Count NEW bans from the journal instead (restores excluded).
      echo "# HELP host_f2b_new_bans_1h fail2ban bans issued in the last hour (journal, restored bans excluded)"
      echo "# TYPE host_f2b_new_bans_1h gauge"
      echo "host_f2b_new_bans_1h $(journalctl -u fail2ban --since -1h --no-pager -q 2>/dev/null | grep -E '\] Ban ' | grep -vc 'Restore Ban')"
      ''}
      echo "# HELP host_sshd_auth_failures_1h sshd authentication failures in the last hour (journal)"
      echo "# TYPE host_sshd_auth_failures_1h gauge"
      # -o cat + ^Accepted: only sshd's own "Accepted …" lines count; an "Invalid user <name>" line can embed a forged
      # "Accepted publickey for root …" (AINF-622 audit). [a-z0-9/-] also covers keyboard-interactive/pam.
      sshd_1h=$(journalctl _COMM=sshd-session _COMM=sshd --since -1h --no-pager -q -o cat 2>/dev/null)
      echo "host_sshd_auth_failures_1h $(printf '%s\n' "$sshd_1h" | grep -cE 'Failed |Invalid user|authentication failure|Connection closed by authenticating')"
      ${lib.optionalString ((systemSettings.sshKnownSources or [ ]) != [ ]) ''
      # AINF-498: a SUCCESSFUL login from a source outside the admin set is the signal that matters
      # (failures are ~0: sshd is VPN-only). Known sources come from the profile.
      echo "# HELP host_sshd_accepted_unknown_1h Accepted ssh logins in the last hour from a source not in sshKnownSources"
      echo "# TYPE host_sshd_accepted_unknown_1h gauge"
      echo "host_sshd_accepted_unknown_1h $(printf '%s\n' "$sshd_1h" | grep -oE '^Accepted [a-z0-9/-]+ for [^ ]+ from [0-9a-fA-F.:]+' | awk '{print $NF}' | grep -cvxF -e ${lib.concatMapStringsSep " -e " lib.escapeShellArg systemSettings.sshKnownSources})"
      ''}
      ${lib.optionalString unknownKeyEnable ''
      # AINF-622: accepted login whose (user, key fingerprint) is not in the build-time set. Non-publickey
      # methods count as fingerprint "none(<method>)". The source address is a label for context only.
      echo "# HELP host_sshd_accepted_unknown_key_1h Accepted ssh logins in the last hour whose (user, key) is not authorized in this host's NixOS config"
      echo "# TYPE host_sshd_accepted_unknown_key_1h gauge"
      echo "# HELP host_sshd_unknown_key_logins_1h Those logins per user, key fingerprint and source address"
      echo "# TYPE host_sshd_unknown_key_logins_1h gauge"
      printf '%s\n' "$sshd_1h" \
        | grep -oE '^Accepted [a-z0-9/-]+ for [^ ]+ from [0-9a-fA-F.:]+ port [0-9]+ ssh2(: [A-Z0-9-]+ SHA256:[A-Za-z0-9+/]+)?' \
        | awk -v known=${knownKeys} '
            BEGIN { while ((getline l < known) > 0) k[l] = 1 }
            {
              u = $4; gsub(/[^A-Za-z0-9._@-]/, "_", u)
              fp = ($2 == "publickey" && $11 != "") ? $11 : "none(" $2 ")"
              if (!((u " " fp) in k)) { n++; c[u "\t" fp "\t" $6]++ }
            }
            END {
              print "host_sshd_accepted_unknown_key_1h " n + 0
              for (x in c) { split(x, a, "\t"); printf "host_sshd_unknown_key_logins_1h{user=\"%s\",fingerprint=\"%s\",source=\"%s\"} %d\n", a[1], a[2], a[3], c[x] }
            }'
      ''}
      ${lib.optionalString config.services.headscale.enable ''
      echo "# HELP host_headscale_auth_errors_1h Headscale registration/auth errors in the last hour (journal)"
      echo "# TYPE host_headscale_auth_errors_1h gauge"
      echo "host_headscale_auth_errors_1h $(journalctl -u headscale --since -1h --no-pager -q 2>/dev/null | grep -ciE 'invalid auth id|unsupported client version|failed to (validate|authenticate)|unauthorized')"
      ''}
      ${lib.optionalString config.services.nginx.enable ''
      # nginx writes access.log to a file (error.log goes to stderr/journal). Count 4xx in the last hour.
      if [ -r /var/log/nginx/access.log ]; then
        n4=$(tail -n 50000 /var/log/nginx/access.log | awk -v since="$(date -d '-1 hour' +%s)" '
          BEGIN { split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", m, " "); for (i = 1; i <= 12; i++) mon[m[i]] = i }
          {
            if (match($0, /\[[0-9]+\/[A-Za-z]+\/[0-9]+:[0-9]+:[0-9]+:[0-9]+/)) {
              t = substr($0, RSTART + 1, RLENGTH - 1); split(t, a, /[\/:]/)
              ts = mktime(a[3] " " mon[a[2]] " " a[1] " " a[4] " " a[5] " " a[6])
              if (ts >= since && $9 ~ /^4[0-9][0-9]$/) c++
            }
          } END { print c + 0 }')
        echo "# HELP host_nginx_4xx_1h nginx responses with a 4xx status in the last hour (access.log)"
        echo "# TYPE host_nginx_4xx_1h gauge"
        echo "host_nginx_4xx_1h ''${n4:-0}"
      fi
      # AINF-498: auth failures on the tailnet *.local vhosts (nginx-local, format local_noquery:
      # addr [time tz] host "METHOD uri proto" status …) — 499 (client gone) is not a failure.
      # The host's own tailnet IP is excluded: plane-dev's e2e/L4 suites run from the VPS and expect 401/403
      # (26/h of them during a run, 2026-11-04).
      if [ -r /var/log/nginx/local-access.log ]; then
        nl=$(tail -n 100000 /var/log/nginx/local-access.log | awk -v since="$(date -d '-1 hour' +%s)" '
          BEGIN { split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", m, " "); for (i = 1; i <= 12; i++) mon[m[i]] = i }
          {
            if (match($0, /\[[0-9]+\/[A-Za-z]+\/[0-9]+:[0-9]+:[0-9]+:[0-9]+/)) {
              t = substr($0, RSTART + 1, RLENGTH - 1); split(t, a, /[\/:]/)
              ts = mktime(a[3] " " mon[a[2]] " " a[1] " " a[4] " " a[5] " " a[6])
              if (ts >= since && ($8 == "401" || $8 == "403") && $1 != "${systemSettings.nginxLocalSelfIp or "100.64.0.6"}") c++
            }
          } END { print c + 0 }')
        echo "# HELP host_nginx_local_auth_fail_1h 401/403 on the tailnet *.local vhosts in the last hour (local-access.log)"
        echo "# TYPE host_nginx_local_auth_fail_1h gauge"
        echo "host_nginx_local_auth_fail_1h ''${nl:-0}"
      fi
      ''}
      ${lib.optionalString (systemSettings.firewallEgressObserveEnable or false) ''
      # AINF-498: the unlimited counting rule in egress-obs (the LOG after it is rate-limited).
      eo=$(${pkgs.iptables}/bin/iptables -w -xnvL nixos-fw-egress-obs 2>/dev/null | awk '/egress-odd-count/ {print $1; exit}')
      echo "# HELP host_egress_odd_new_total NEW public connections of the docker uid to an unexpected port (since firewall load)"
      echo "# TYPE host_egress_odd_new_total counter"
      echo "host_egress_odd_new_total ''${eo:-0}"
      ''}
      ${lib.optionalString (systemSettings.secnewsClaimEnable or false) ''
      # AINF-533: security news run results left by DESK/X13 (or the VPS fallback) as runs/<day>/done.<host>
      # = "<status> <token-days-left> <epoch>". Stale/failed runs and token expiry alert in Grafana.
      sn_last=0; sn_ok=0; sn_latest_st=""
      sn_tok=""
      for f in $(ls -1 /var/lib/secnews/runs/*/done.* 2>/dev/null | sort | tail -n 40); do
        read -r st td ts < "$f" || continue
        h=''${f##*/done.}
        [[ "$ts" =~ ^[0-9]+$ && "$td" =~ ^-?[0-9]+$ ]] || continue
        if [ "$ts" -gt "$sn_last" ]; then sn_last=$ts; sn_latest_st=$st; fi
        [ "$st" = ok ] && [ "$ts" -gt "$sn_ok" ] && sn_ok=$ts
        [ "$td" -ge 0 ] && sn_tok="$sn_tok $h:$((ts + td * 86400))"
      done
      if [ "$sn_last" -gt 0 ]; then
        echo "# HELP secnews_last_run_timestamp Last security-news run that reported a result"
        echo "# TYPE secnews_last_run_timestamp gauge"
        echo "secnews_last_run_timestamp $sn_last"
        echo "# HELP secnews_last_ok_timestamp Last security-news run that finished without a failed stage"
        echo "# TYPE secnews_last_ok_timestamp gauge"
        echo "secnews_last_ok_timestamp $sn_ok"
        echo "# HELP secnews_last_status_ok 1 when the latest run reported ok"
        echo "# TYPE secnews_last_status_ok gauge"
        echo "secnews_last_status_ok{status=\"$sn_latest_st\"} $([ "$sn_latest_st" = ok ] && echo 1 || echo 0)"
        echo "# HELP secnews_token_expiry_timestamp Expiry of the Claude setup-token per workstation (mint mtime + 365 d)"
        echo "# TYPE secnews_token_expiry_timestamp gauge"
        # newest report per host wins (files are sorted by day)
        declare -A sn_exp=()
        for e in $sn_tok; do sn_exp[''${e%%:*}]=''${e#*:}; done
        for h in "''${!sn_exp[@]}"; do echo "secnews_token_expiry_timestamp{host=\"$h\"} ''${sn_exp[$h]}"; done
      fi
      ''}
      ${lib.optionalString (systemSettings.journalUploadEnable or false) ''
      # AINF-498: journal-upload writes its cursor after every accepted batch; a stale state file =
      # nothing reached the receiver (NAS asleep for a few hours is normal, days is not).
      st=/var/lib/systemd/journal-upload/state
      echo "# HELP host_journal_upload_state_age Seconds since journal-upload last advanced its cursor"
      echo "# TYPE host_journal_upload_state_age gauge"
      if [ -e "$st" ]; then echo "host_journal_upload_state_age $(( $(date +%s) - $(stat -c %Y "$st") ))"; else echo "host_journal_upload_state_age -1"; fi
      ''}
      # AINF-490: the weekly auto-update rebuilt happily from a dead stable branch for 4 months —
      # expose the age of the nixpkgs-stable lock so a branch that stops moving fires an alert.
      LOCK=/home/${username}/.dotfiles/flake.lock
      if [ -r "$LOCK" ]; then
        lm=$(${pkgs.jq}/bin/jq -r '.nodes["nixpkgs-stable"].locked.lastModified // empty' "$LOCK" 2>/dev/null)
        if [ -n "$lm" ]; then
          echo "# HELP nixos_nixpkgs_stable_last_modified lastModified of the nixpkgs-stable input in the repo flake.lock"
          echo "# TYPE nixos_nixpkgs_stable_last_modified gauge"
          echo "nixos_nixpkgs_stable_last_modified $lm"
        fi
      fi
      # Newer stable channel than the one in flake.nix? NixOS releases YY.05 / YY.11; probe the
      # next two names on channels.nixos.org. The channel exists from branch-off as a beta and answers
      # git-revision too (2026-11-28 false CRITICAL: nixos-26.11 → nixos-26.11beta285.3068c73a96a6), so
      # only a final URL (all redirects followed) of nixos-YY.MM.<number> counts as released. A network
      # failure also reads 0; NixpkgsStableChannelStale is the backstop.
      FLAKE=/home/${username}/.dotfiles/flake.nix
      cur=$(sed -n 's/.*nixpkgs-stable\.url *= *"nixpkgs\/nixos-\([0-9][0-9]\.[0-9][0-9]\)".*/\1/p' "$FLAKE" 2>/dev/null | head -1)
      if [ -n "$cur" ]; then
        yy=''${cur%%.*}; mm=''${cur##*.}
        if [ "$mm" = "05" ]; then n1="$yy.11"; n2="$((yy + 1)).05"; else n1="$((yy + 1)).05"; n2="$((yy + 1)).11"; fi
        newer=0; found=""
        for c in "$n1" "$n2"; do
          loc=$(${pkgs.curl}/bin/curl -sIL -m 5 -o /dev/null -w '%{url_effective}' "https://channels.nixos.org/nixos-$c") || loc=""
          case "$loc" in */nixos-"$c".[0-9]*) newer=1; found="$c" ;; esac
        done
        echo "# HELP nixos_newer_stable_available 1 when channels.nixos.org has released (not beta) a newer nixos-YY.MM than flake.nix's nixpkgs-stable"
        echo "# TYPE nixos_newer_stable_available gauge"
        echo "nixos_newer_stable_available{current=\"$cur\",newest=\"''${found:-$cur}\"} $newer"
      fi
      ${lib.optionalString (systemSettings.rebootNoticeEnable or false) ''
      # AINF-637 phase 5: booted system vs the next boot + rootless dockerd vs the configured one + a blocked lock
      REBOOT_PROFILE_NAME=$(cat /home/${username}/.dotfiles/.active-profile 2>/dev/null) \
        REBOOT_LAST_DEPLOY=/home/${username}/.local/state/dotfiles/last-deploy.json REBOOT_DOCKER_USER=${username} \
        ${lib.optionalString rootless "REBOOT_DOCKERD_PKG=${config.virtualisation.docker.rootless.package}"} \
        bash ${../../scripts/reboot-signal.sh} prom
      ''}
      echo "# HELP host_health_last_success_timestamp Unix time this textfile was written"
      echo "# TYPE host_health_last_success_timestamp gauge"
      echo "host_health_last_success_timestamp $(date +%s)"
    } > "$TMP"
    mv "$TMP" "$OUT"
    chmod 644 "$OUT"
  '';
in
lib.mkIf enabled {
  systemd.tmpfiles.rules = [ "d ${textfileDir} 0775 root wheel -" ];

  systemd.services.host-health-metrics = {
    description = "Docker daemon + failed units metrics for Prometheus textfile collector";
    after = [ "network.target" ];
    path = [ pkgs.coreutils pkgs.systemd pkgs.util-linux pkgs.gnused pkgs.gnugrep pkgs.gawk ]
      ++ lib.optionals (systemSettings.rebootNoticeEnable or false) [ pkgs.bash pkgs.jq pkgs.procps pkgs.diffutils ];
    serviceConfig = {
      Type = "oneshot";
      # Every-minute oneshot: 3 unit lines + 4 runuser pam_unix lines per run (AINF-467: ~590 lines/h with
      # tailscale-metrics). notice keeps PID 1's failure lines (warning); the script's stderr (info) is dropped.
      LogLevelMax = "notice";
      ExecStart = script;
    };
  };

  systemd.timers.host-health-metrics = {
    description = "Host health metrics timer (every minute)";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitActiveSec = "1min";
    };
  };
}
