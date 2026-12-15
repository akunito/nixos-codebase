# pfSense packet-filter stats → Prometheus textfile (pfsense_pf_*)
#
# pfSense runs NET-SNMP, which has no BEGEMOT-PF-MIB: the pfStatusRunning/pfStateTableCount OIDs in
# prometheus-snmp.nix return nothing (pfsense.json "No data" since the NET-SNMP switch; found 2026-10-29).
# One long-lived SSH session streams `pfctl -si` every 30 s instead of a login per sample: 1440
# logins/day would push real events out of pfSense's small rotating auth log. Uses akunito's existing
# key to admin@pfSense (same one prometheus-pfsense-backup.nix uses); /dev/pf is root-only.
# Hardening follow-up: a dedicated key with restrict,from=,command= in admin's authorized_keys.
#
# Feature flag: prometheusPfsensePfStatsEnable

{ pkgs, lib, systemSettings, ... }:

let
  pfsenseHost = (lib.findFirst (t: t.name == "pfsense") { host = "192.168.8.1"; }
    (systemSettings.prometheusSnmpTargets or [ ])).host;
  outFile = "/var/lib/prometheus-node-exporter/textfile/pfsense_pf.prom";

  # Blocks end with "===". The .tmp sibling is ignored by the textfile collector (only *.prom is read).
  parser = pkgs.writeText "pfstats.awk" ''
    /^Status:/              { run = ($2 == "Enabled") ? 1 : 0 }
    /^State Table/          { sec = "state"; next }
    /^Counters/             { sec = "cnt"; next }
    /^[A-Z]/                { sec = "" }
    sec == "state" && $1 == "current"  { cur = $3 }
    sec == "state" && $1 == "searches" { se = $2 }
    sec == "state" && $1 == "inserts"  { ins = $2 }
    sec == "state" && $1 == "removals" { rem = $2 }
    sec == "cnt"   && $1 == "match"    { m = $2 }
    /^===$/ {
      if (cur == "") next
      tmp = out ".tmp"
      printf "# TYPE pfsense_pf_running gauge\npfsense_pf_running %d\n", run > tmp
      printf "# TYPE pfsense_pf_states gauge\npfsense_pf_states %s\n", cur >> tmp
      printf "# TYPE pfsense_pf_state_searches_total counter\npfsense_pf_state_searches_total %s\n", se >> tmp
      printf "# TYPE pfsense_pf_state_inserts_total counter\npfsense_pf_state_inserts_total %s\n", ins >> tmp
      printf "# TYPE pfsense_pf_state_removals_total counter\npfsense_pf_state_removals_total %s\n", rem >> tmp
      printf "# TYPE pfsense_pf_match_total counter\npfsense_pf_match_total %s\n", m >> tmp
      printf "# TYPE pfsense_pf_last_success_timestamp gauge\npfsense_pf_last_success_timestamp %d\n", systime() >> tmp
      close(tmp)
      system("mv -f " tmp " " out)
      run = 0; cur = ""; se = ""; ins = ""; rem = ""; m = ""
    }
  '';
in
lib.mkIf (systemSettings.prometheusPfsensePfStatsEnable or false) {
  systemd.services.pfsense-pfstats = {
    description = "Stream pfSense pfctl -si into a Prometheus textfile";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.openssh pkgs.gawk pkgs.coreutils ];
    # Staleness is alerted from pfsense_pf_last_success_timestamp (grafana.nix pfsense_alerts): the
    # collector serves the last file forever, so a dead stream must not look healthy.
    script = ''
      set -o pipefail
      ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
        -o StrictHostKeyChecking=accept-new admin@${pfsenseHost} \
        'while :; do /sbin/pfctl -si; echo ===; sleep 30; done' \
        | gawk -v out=${outFile} -f ${parser}
    '';
    serviceConfig = {
      Type = "simple";
      User = "akunito"; # wheel: may write into the 0775 root:wheel textfile dir
      Restart = "always";
      RestartSec = "30s";
    };
  };
}
