# Sweep decrypted copies of this repo out of /nix/store (AINF-505 / AINF-503, 2026-10-24).
#
# Measured gotcha: every flake evaluation of the dotfiles (install.sh, nix build, the farm) copies the
# whole checkout — git-crypt files DECRYPTED — into /nix/store/<hash>-source, mode 0444 for every
# uid. On 2026-10-24 the VPS held 34 such copies and DESK 13, and both hosts serve their store with
# harmonia to the tailnet (any path can be fetched by whoever knows its hash; the hash is derivable
# by anyone holding the same tree and is written into every .drv). With keep-derivations = true the
# .drv files of live outputs pin those copies forever, so `nix store delete` fails with "still alive".
#
# This module (hosts that serve a cache, or any host that wants it): keep-derivations = false and an
# hourly root timer that deletes every *-source path containing secrets/domains.nix; a textfile
# metric counts what is left so Prometheus can alert (NixStoreSecretsCopies).
{ config, lib, pkgs, systemSettings, ... }:
let
  enabled = systemSettings.nixStoreSourceSweepEnable or false;
  promDir = "/var/lib/prometheus-node-exporter/textfile";
in
lib.mkIf enabled {
  nix.settings.keep-derivations = false;

  systemd.services.nix-store-source-sweep = {
    description = "Delete decrypted dotfiles copies from /nix/store";
    path = [ config.nix.package pkgs.coreutils pkgs.findutils pkgs.gnused ];
    serviceConfig = { Type = "oneshot"; Nice = 19; IOSchedulingClass = "idle"; };
    script = ''
      set -u
      found=0; left=0
      for s in /nix/store/*-source; do
        [ -f "$s/secrets/domains.nix" ] || continue
        found=$((found + 1))
        if ! err=$(nix store delete "$s" 2>&1 >/dev/null); then
          left=$((left + 1))
          # DESK 2026-11-20 13:08 → 11-21 21:26: one copy outlived 30 sweeps and was gone before anyone looked;
          # what held it was never known. Log delete's own error + referrers + GC roots while it is alive (--roots
          # misses temp roots of a running eval and unrooted referrers, hence all three).
          echo "still alive: $s"; printf '%s\n' "$err" | tail -n 3
          echo "  referrers:"; nix-store --query --referrers "$s" 2>&1 | head -n 10
          echo "  roots:"; nix-store --query --roots "$s" 2>&1 | head -n 10
        fi
      done
      echo "decrypted repo copies: $found found, $left could not be deleted"
      if [ -d ${promDir} ]; then
        {
          echo "# HELP nix_store_secrets_copies decrypted copies of the dotfiles left in /nix/store after the sweep"
          echo "# TYPE nix_store_secrets_copies gauge"
          echo "nix_store_secrets_copies $left"
          echo "# HELP nix_store_source_sweep_last_run_timestamp Unix time of the last sweep"
          echo "# TYPE nix_store_source_sweep_last_run_timestamp gauge"
          echo "nix_store_source_sweep_last_run_timestamp $(date +%s)"
        } > ${promDir}/nix_store_sweep.prom.tmp && mv ${promDir}/nix_store_sweep.prom.tmp ${promDir}/nix_store_sweep.prom
      fi
    '';
  };
  systemd.timers.nix-store-source-sweep = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "15min";
      OnUnitActiveSec = "1h";
      RandomizedDelaySec = "5min";
      Unit = "nix-store-source-sweep.service";
    };
  };
}
