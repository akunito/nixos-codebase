# Vaultwarden DR, NAS side (AINF-511): dormant standby. Nothing starts by itself; `vault-dr-up` restores the newest
# encrypted copy and starts it, `vault-dr-down` saves what was edited and stops it. Runbook: docs/akunito/infrastructure/services/vaultwarden-dr.md.
# Private PostgreSQL cluster (unix socket + peer, no TCP), created by vault-dr-up inside ${base}/live: the host gets no permanent database service.
# Vaultwarden listens on 127.0.0.1 only; NPM (rootless) reaches it as 10.0.2.2:8222 (dockerRootlessHostLoopback). Port 443
# is opened to the LAN only while the standby runs: normally *.local clients arrive over tailscale0, which dies with the VPS (Headscale).
{ lib, pkgs, pkgs-unstable, systemSettings, userSettings, ... }:
let
  base = "/var/lib/vaultwarden-dr";
  user = "vwstandby";
  run = "/run/vaultwarden-dr";
  pg = pkgs.postgresql_17;
  vw = pkgs-unstable.vaultwarden.override { dbBackend = "postgresql"; };
  port = toString (systemSettings.vaultwardenPort or 8222);
  domain = systemSettings.vaultwardenDomain;
  lan = systemSettings.vaultwardenStandbyLan;
  probeHost = systemSettings.vaultwardenStandbyProbeHost;
  probeIp = systemSettings.vaultwardenStandbyProbeIp;
  receiver = pkgs.writeShellScript "vault-dr-receive" ''
    export PATH=${lib.makeBinPath [ pkgs.rsync pkgs.coreutils ]}
    exec ${pkgs.rrsync}/bin/rrsync -wo -no-del -no-overwrite ${base}/incoming
  '';
  # -D before -I: deleted first so a crash-restart cannot stack copies of the rule.
  rule = "nixos-fw -s ${lan} -p tcp --dport 443 -j nixos-fw-accept";
  fw = op: "${pkgs.iptables}/bin/iptables -w ${op} ${rule}";
  common = ''
    set -euo pipefail
    umask 077
    [ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }
    live=${base}/live
    newest() { find ${base}/incoming -maxdepth 1 -name 'vault-*.tar.age' -printf '%f\n' | sort | tail -n1; }
  '';
  tool = name: text: pkgs.writeShellApplication {
    inherit name;
    runtimeInputs = [ pkgs.age pkgs.gnutar pkgs.curl pkgs.coreutils pkgs.findutils pkgs.util-linux pkgs.gnugrep pkgs.systemd pg vw ];
    excludeShellChecks = [ "SC2034" "SC2329" ];
    text = common + text;
  };
  tools = [
    (tool "vault-dr-keygen" ''
      [ ! -e ${base}/identity.age ] || { echo "${base}/identity.age already exists" >&2; exit 1; }
      key=$(age-keygen 2>/dev/null)
      echo "Choose the DR passphrase and keep it offline: without it the copies cannot be opened."
      printf '%s\n' "$key" | age -p -a -o ${base}/identity.age
      printf '%s\n' "$key" | age-keygen -y > ${base}/recipient
      echo "vaultwardenDrRecipient for the VPS_PROD profile:"
      cat ${base}/recipient
    '')
    (tool "vault-dr-status" ''
      echo "newest copy: $(newest)"
      [ -e "$live/.ready" ] && echo "restored standby present in $live"
      systemctl is-active vaultwarden-dr.service || true
    '')
    (tool "vault-dr-up" ''
      drill=0; oldschema=0; resume=0; file=""
      while [ $# -gt 0 ]; do case "$1" in
        --drill) drill=1 ;;
        --old-schema) oldschema=1 ;;
        --resume) resume=1 ;;
        --file) file=$2; shift ;;
        *) echo "usage: vault-dr-up [--drill] [--resume] [--old-schema] [--file COPY]" >&2; exit 2 ;;
      esac; shift; done
      # Two live copies diverge: refuse while the VPS answers.
      if curl -fsS -k -m 8 -o /dev/null --resolve ${probeHost}:443:${probeIp} https://${probeHost}/alive 2>/dev/null && [ $drill = 0 ]; then
        echo "Vaultwarden on the VPS still answers. Use it, or --drill to rehearse." >&2; exit 1
      fi
      if [ -e "$live/.ready" ]; then
        echo "A standby restored on $(stat -c %y "$live/.ready") is still here. Newest copy from the VPS: $(newest)"
        [ $resume = 1 ] || { echo "--resume to continue it, or vault-dr-down first to start from the newest copy." >&2; exit 1; }
        systemctl start vaultwarden-dr.service; exit 0
      fi
      pending=$(find ${base}/failback -maxdepth 1 -name 'failback-*.tar.age' -printf '%p\n' | sort)
      if [ -n "$pending" ] && [ -z "$file" ]; then
        echo "Edits made on an earlier standby were never copied back to the VPS:" >&2; echo "$pending" >&2
        echo "Continue from one with --file, or move it to ${base}/failback/merged once it is on the VPS." >&2; exit 1
      fi
      [ -n "$file" ] || file=${base}/incoming/$(newest)
      [ -f "$file" ] || { echo "no copy found in ${base}/incoming" >&2; exit 1; }
      echo "Copy: $file"
      systemctl stop vaultwarden-dr.service vaultwarden-dr-db.service
      rm -rf "$live"
      install -d -m 0700 -o ${user} -g ${user} "$live"
      trap '[ -e "$live/.ready" ] || { systemctl stop vaultwarden-dr-db.service || true; rm -rf "$live"; }' EXIT
      age -d -i ${base}/identity.age "$file" | tar -xf - --no-same-owner -C "$live"
      have=$(vaultwarden --version | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)
      want=$(cat "$live/version")
      if [ "$have" != "$want" ]; then
        if [ "$(printf '%s\n%s\n' "$have" "$want" | sort -V | tail -n1)" = "$want" ]; then
          echo "The copy comes from Vaultwarden $want, this host has the older $have: its schema may be too new." >&2; [ $oldschema = 1 ] || exit 1
        fi
        echo "WARNING: $have here, $want on the VPS. Upgrade the VPS before copying edits back."
      fi
      [ -s "$live/data/rsa_key.pem" ] || { echo "copy has no rsa_key.pem: clients would be logged out" >&2; exit 1; }
      echo "$have" > "$live/version" # the binary that migrates the schema; the failback bundle carries it
      chown -R ${user}:${user} "$live"
      runuser -u ${user} -- initdb -D "$live/pg" -E UTF8 --locale=C.UTF-8 -A peer >/dev/null
      systemctl start vaultwarden-dr-db.service
      as_pg() { (cd /; runuser -u ${user} -- env PGHOST=${run} "$@"); }
      as_pg createdb vaultwarden
      as_pg pg_restore --no-owner --no-acl --exit-on-error -d vaultwarden "$live/db.dump"
      echo "Restored: $(as_pg psql -d vaultwarden -Atc 'select count(*) from users') users, $(as_pg psql -d vaultwarden -Atc 'select count(*) from ciphers') items"
      touch "$live/.ready"
      systemctl start vaultwarden-dr.service
      echo "Standby up. Next: pfSense host override ${probeHost} -> ${systemSettings.vaultwardenStandbyLanIp} (the enp6s0 LAN leg, NOT 192.168.20.200: rpfilter drops LAN sources on bond0). Never log a client out."
    '')
    (tool "vault-dr-down" ''
      systemctl stop vaultwarden-dr.service
      [ -e "$live/.ready" ] || { echo "no standby to stop"; exit 0; }
      if [ "''${1:-}" != --discard ]; then
        systemctl start vaultwarden-dr-db.service
        (cd /; runuser -u ${user} -- pg_dump -h ${run} --format=custom vaultwarden) > "$live/db.dump"
        out=${base}/failback/failback-$(date -u +%Y%m%dT%H%M%SZ).tar.age
        tar -cf - -C "$live" --exclude=data/icon_cache db.dump version data | age -R ${base}/recipient -o "$out.tmp"
        mv "$out.tmp" "$out"
        echo "Edited state saved in $out"
      fi
      systemctl stop vaultwarden-dr-db.service
      rm -rf "$live"
      echo "Standby down. Remove the pfSense host override."
    '')
  ];
in
lib.mkIf (systemSettings.vaultwardenStandbyEnable or false) {
  # The options are joined with a comma: an entry without from= would render an invalid line that sshd silently rejects.
  assertions = map (k: { assertion = lib.hasPrefix "from=" k; message = "vaultwardenStandbyPushKeys entries must start with from=\"<tailnet IP>\": ${k}"; }) (systemSettings.vaultwardenStandbyPushKeys or [ ]);

  users.users.${user} = { isSystemUser = true; group = user; };
  users.groups.${user} = { };
  users.users.${userSettings.username}.openssh.authorizedKeys.keys =
    map (k: "restrict,command=\"${receiver}\",${k}") (systemSettings.vaultwardenStandbyPushKeys or [ ]);

  environment.systemPackages = tools;

  systemd.tmpfiles.rules = [
    "d ${base} 0711 root root -"
    # No age: tmpfiles would delete the only copies in a VPS outage longer than it. vaultwarden-dr-prune keeps the newest 100.
    "d ${base}/incoming 0700 ${userSettings.username} users -"
    "d ${base}/failback 0700 root root -"
    "d ${base}/failback/merged 0700 root root -"
  ];

  # A firewall reload flushes nixos-fw, and with it the rule ExecStartPost added.
  networking.firewall.extraCommands = ''
    if ${pkgs.systemd}/bin/systemctl is-active -q vaultwarden-dr.service; then iptables -w -I ${rule}; fi
  '';

  # Split brain: the VPS came back while the standby still takes edits.
  systemd.services.vaultwarden-dr-watch = {
    unitConfig.ConditionPathExists = "${base}/live/.ready";
    serviceConfig.Type = "oneshot";
    script = ''
      ${pkgs.systemd}/bin/systemctl is-active -q vaultwarden-dr.service || exit 0
      if ${pkgs.curl}/bin/curl -fsS -k -m 8 -o /dev/null --resolve ${probeHost}:443:${probeIp} https://${probeHost}/alive 2>/dev/null; then
        /run/current-system/sw/bin/infra-notify send "⚠️ Vaultwarden runs on the VPS and on the NAS standby at once: run vault-dr-down on the NAS" || true
      fi
    '';
  };
  systemd.timers.vaultwarden-dr-watch = { wantedBy = [ "timers.target" ]; timerConfig.OnCalendar = "*:0/15"; };
  systemd.services.vaultwarden-dr-prune = {
    serviceConfig.Type = "oneshot";
    path = [ pkgs.findutils pkgs.coreutils ];
    script = ''
      find ${base}/incoming -maxdepth 1 -name 'vault-*.tar.age' | sort | head -n -100 | xargs -r rm -f --
    '';
  };
  systemd.timers.vaultwarden-dr-prune = { wantedBy = [ "timers.target" ]; timerConfig.OnCalendar = "*-*-* 17:05:00"; };

  # No wantedBy on either unit: dormant until vault-dr-up.
  systemd.services.vaultwarden-dr-db = {
    description = "PostgreSQL for the Vaultwarden standby";
    serviceConfig = {
      Type = "notify";
      User = user;
      Group = user;
      RuntimeDirectory = "vaultwarden-dr";
      RuntimeDirectoryMode = "0700";
      ExecStart = "${pg}/bin/postgres -D ${base}/live/pg -k ${run} -c listen_addresses=";
      Restart = "on-failure";
      KillSignal = "SIGINT"; # fast shutdown
      TimeoutStopSec = 60;
    };
  };
  systemd.services.vaultwarden-dr = {
    description = "Vaultwarden standby (AINF-511)";
    bindsTo = [ "vaultwarden-dr-db.service" ];
    after = [ "vaultwarden-dr-db.service" ];
    unitConfig.ConditionPathExists = "${base}/live/.ready";
    environment = {
      DOMAIN = "https://${domain}"; # same as the VPS, or every client session (JWT issuer) is invalid
      DATA_FOLDER = "${base}/live/data";
      DATABASE_URL = "postgresql://${user}@%%2Frun%%2Fvaultwarden-dr/vaultwarden";
      WEB_VAULT_FOLDER = "${pkgs-unstable.vaultwarden.webvault}/share/vaultwarden/vault";
      ROCKET_ADDRESS = "127.0.0.1";
      ROCKET_PORT = port;
      SIGNUPS_ALLOWED = "false";
    };
    serviceConfig = {
      User = user;
      Group = user;
      ExecStart = lib.getExe vw;
      ExecStartPost = [ "-+${fw "-D"}" "+${fw "-I"}" ];
      ExecStopPost = [ "-+${fw "-D"}" ];
      Restart = "on-failure";
      RestartSec = 5;
      ProtectSystem = "strict";
      ReadWritePaths = [ "${base}/live/data" ];
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  };
}
