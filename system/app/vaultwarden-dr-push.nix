# Vaultwarden DR, VPS side (AINF-511): an age-encrypted copy of the DB + data dir to NAS_PROD, hourly while the NAS is awake.
# Plan: docs/akunito/plans/vaultwarden-dr.md. NAS side: vaultwarden-standby.nix.
# The NAS only ever holds ciphertext: the age identity lives there passphrase-encrypted (vault-dr-keygen), the recipient here.
# age is authenticated, so a truncated or altered copy fails at decryption: no checksum manifest is needed.
# config.json is left out: the admin panel's overrides beat the environment and would re-point DOMAIN/SMTP on the standby.
# The ssh key is generated on this host; its public half goes into the NAS profile (vaultwardenStandbyPushKeys).
{ config, lib, pkgs, systemSettings, ... }:
let
  state = "/var/lib/vaultwarden-dr-push";
  recipient = systemSettings.vaultwardenDrRecipient or "";
  target = systemSettings.vaultwardenDrTarget or "akunito@100.64.0.1";
  dataDir = "/var/lib/vaultwarden";
  rel = lib.removePrefix "/" dataDir;
  prom = "/var/lib/prometheus-node-exporter/textfile";
in
lib.mkIf (systemSettings.vaultwardenDrPushEnable or false) {
  systemd.services.vaultwarden-dr-push = {
    description = "Push an encrypted Vaultwarden copy to the NAS standby";
    after = [ "network-online.target" "postgresql.service" ];
    wants = [ "network-online.target" ];
    path = [ pkgs.age pkgs.gnutar pkgs.rsync pkgs.openssh pkgs.util-linux pkgs.gnugrep config.services.postgresql.package ];
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "vaultwarden-dr-push";
      StateDirectoryMode = "0700";
      RuntimeDirectory = "vaultwarden-dr-push";
      RuntimeDirectoryMode = "0700";
      TimeoutStartSec = "15min";
      ProtectHome = true;
      ProtectSystem = "strict";
      ReadWritePaths = [ "-${prom}" ];
      PrivateTmp = true;
    };
    script = ''
      set -euo pipefail
      umask 077
      key=${state}/id_ed25519
      [ -s "$key" ] || ssh-keygen -q -t ed25519 -N "" -C vaultwarden-dr@vps-prod -f "$key"
      recipient=${lib.escapeShellArg recipient}
      if [ -z "$recipient" ]; then
        echo "vaultwardenDrRecipient is empty: nothing pushed. Public key for the NAS profile: $(cat "$key.pub")"
        exit 0
      fi
      work=$RUNTIME_DIRECTORY
      runuser -u postgres -- pg_dump --format=custom vaultwarden > "$work/db.dump"
      pg_restore --list "$work/db.dump" | grep -c 'TABLE DATA public users ' >/dev/null || { echo "dump has no users table"; exit 1; }
      # Without the JWT key the standby would mint a new one: every client is logged out and loses its offline cache.
      [ -s ${dataDir}/rsa_key.pem ] || { echo "no rsa_key.pem in ${dataDir}"; exit 1; }
      ${lib.getExe config.services.vaultwarden.package} --version | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 > "$work/version"
      [ -s "$work/version" ] || { echo "could not read the Vaultwarden version"; exit 1; }
      name=vault-$(date -u +%Y%m%dT%H%M%SZ).tar.age
      # tar exits 1 when a file changes while it is read: the live data dir may do that.
      { tar -cf - --warning=no-file-changed --exclude=${rel}/icon_cache --exclude=${rel}/config.json --exclude=${rel}/tmp \
          --transform='s,^${rel},data,' -C "$work" db.dump version -C / ${rel} || [ $? -eq 1 ]; } \
        | age -r "$recipient" -o "$work/$name"
      # Only an unreachable port counts as "asleep"; a refused key must fail loudly.
      if ! timeout 15 ${pkgs.bash}/bin/bash -c ': > /dev/tcp/${lib.last (lib.splitString "@" target)}/22' 2>/dev/null; then
        echo "NAS unreachable, retry next hour"; exit 0
      fi
      rsync --timeout=60 --chmod=F0600 -e "ssh -i $key -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=${state}/known_hosts" \
        "$work/$name" ${lib.escapeShellArg target}:"$name"
      if [ -d ${prom} ]; then
        # mktemp would leave 0600 (umask): node-exporter runs as another user.
        printf 'vaultwarden_dr_push_last_success_timestamp %s\n' "$(date +%s)" > ${prom}/vaultwarden_dr.prom.tmp
        chmod 644 ${prom}/vaultwarden_dr.prom.tmp
        mv ${prom}/vaultwarden_dr.prom.tmp ${prom}/vaultwarden_dr.prom
      fi
      echo "pushed $name"
    '';
  };
  systemd.timers.vaultwarden-dr-push = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "*-*-* 16..22:20:00"; # NAS awake 16:00-23:00
  };
}
