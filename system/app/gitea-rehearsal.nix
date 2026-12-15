# Gitea 28 rehearsal instance — AINF-638, docs/akunito/plans/gitea-28-migration-runbook.md (§4). Throwaway.
#
# A NixOS container "gitea28" next to the live Gitea, because the gitea module is single-instance and only a
# NixOS container runs the exact module + package the cutover will run (preStart: secrets, migrate, regenerate
# hooks; sandbox; TimeoutStartSec). Own PostgreSQL 17 inside the container: a restore can never touch the host DB.
#
# Phases (systemSettings.giteaRehearsalPhase), both on nixpkgs-stable's module like production:
#   "upgrade"  — nixpkgs-stable's gitea (28.4.0 since 8c5f4a7) on /var/lib/gitea28 + DB gitea28: the cutover's paths,
#                so the path change and the hook rewrite are rehearsed too.
#   "rollback" — nixpkgs-gitea's package (1.27.3) on /var/lib/gitea + DB gitea, the untouched second copy. This is
#                what production runs under giteaPackagePin (system module + pinned package), so R10 proves the DB
#                lock and 1.27.3 on untouched data — not the rollback procedure itself (GitHub revert, markers, mirror).
#
# Safety, all measured in the runbook, never assumed:
# - autoStart = false, always: a container that fails to start would leave a failed unit after a switch →
#   post-deploy-check "no failed units" (crit) → autoSystemDeploy rolls the lock back. Started by hand (R1).
# - No egress, two layers. Container: every NEW packet out of eth0 rejected (replies to the host pass). Host (below):
#   NEW packets from ve-gitea28 dropped in mangle PREROUTING (before routing, so neither ts-forward's
#   `-o tailscale0 -j ACCEPT` nor the 443 open on every interface is reachable) and anything forwarded to it dropped.
#   Mangle, not filter: tailscaled re-inserts its filter chains at position 1 and would land ahead of ours.
#   Why: a push to the copy of my_nixos queues its GitHub push mirror (+refs/heads/* force, PAT in the repo config);
#   reaching GitHub would rewrite the fleet's fallback. [mirror] ENABLED=false also stops the queue
#   (services/mirror/queue.go:40,61, same lines in v1.27.3 and v28.4.0) — another guard, not the only one.
# - networkd must NOT manage ve-gitea28 (measured 2026-12-02 R8): systemd's shipped 80-container-ve.network gave it
#   169.254.x/16 + 192.168.36.1/28, a DHCP server, RA and IPMasquerade=both (it also asks for global IPv6
#   forwarding, already 1 here via tailscale.nix) — and the host's route to the container picked src 169.254.x, so the
#   container's dst-based reply rule rejected every answer. Hence Unmanaged below and a conntrack-based OUTPUT rule.
# - The container's gitea unit is not wanted at boot: the DB is restored first (R5), then started by hand (R7).
# - Settings are the HOST's (config.services.gitea.settings) minus what the module derives (paths, secrets, DB)
#   with only addresses/ROOT_URL, mailer and mirror overridden.
{ config, lib, inputs, pkgs, systemSettings, ... }:

let
  phase = systemSettings.giteaRehearsalPhase or "upgrade";
  rollback = phase == "rollback";
  hostAddress = "10.250.28.1";
  localAddress = "10.250.28.2";
  system = pkgs.stdenv.hostPlatform.system;
  stableGitea = inputs.nixpkgs-stable.legacyPackages.${system}.gitea;
  pinnedGitea = inputs.nixpkgs-gitea.legacyPackages.${system}.gitea;
  hs = config.services.gitea.settings;
  settings = builtins.removeAttrs hs [ "database" "lfs" "oauth2" "packages" "mailer" ] // {
    repository = builtins.removeAttrs hs.repository [ "ROOT" ];
    security = builtins.removeAttrs hs.security [ "SECRET_KEY" "INTERNAL_TOKEN" "INSTALL_LOCK" ];
    log = builtins.removeAttrs hs.log [ "ROOT_PATH" ];
    server = builtins.removeAttrs hs.server [ "DOMAIN" "STATIC_ROOT_PATH" "LFS_JWT_SECRET" "LFS_START_SERVER" ] // {
      ROOT_URL = "http://${localAddress}:3000/";
      HTTP_ADDR = "0.0.0.0";
      HTTP_PORT = 3000;
      SSH_LISTEN_HOST = "0.0.0.0";
      SSH_DOMAIN = localAddress;
    };
    mailer.ENABLED = false;
    mirror.ENABLED = false;
  };
  veth = "ve-gitea28";
in
lib.mkIf ((systemSettings.giteaRehearsalEnable or false) && (systemSettings.giteaEnable or false)) {
  assertions = [{
    assertion = builtins.elem phase [ "upgrade" "rollback" ];
    message = "giteaRehearsalPhase must be \"upgrade\" or \"rollback\", got \"${phase}\"";
  }];
  warnings = lib.optional (!rollback && !(lib.versionAtLeast stableGitea.version "28"))
    "giteaRehearsal: nixpkgs-stable has gitea ${stableGitea.version}, not 28.x — do not start container gitea28 before the nixpkgs-stable bump (8c5f4a7) is deployed";

  # Host side of the no-egress rule (see header). Delete-then-insert keeps reloads idempotent.
  networking.firewall.extraCommands = ''
    iptables -t mangle -D PREROUTING -i ${veth} -m conntrack ! --ctstate ESTABLISHED,RELATED -j DROP 2>/dev/null || true
    iptables -t mangle -I PREROUTING 1 -i ${veth} -m conntrack ! --ctstate ESTABLISHED,RELATED -j DROP
    iptables -t mangle -D FORWARD -i ${veth} -j DROP 2>/dev/null || true
    iptables -t mangle -I FORWARD 1 -i ${veth} -j DROP
    iptables -t mangle -D FORWARD -o ${veth} -j DROP 2>/dev/null || true
    iptables -t mangle -I FORWARD 1 -o ${veth} -j DROP
    ip6tables -t mangle -D PREROUTING -i ${veth} -j DROP 2>/dev/null || true
    ip6tables -t mangle -I PREROUTING 1 -i ${veth} -j DROP
    ip6tables -t mangle -D FORWARD -i ${veth} -j DROP 2>/dev/null || true
    ip6tables -t mangle -I FORWARD 1 -i ${veth} -j DROP
    ip6tables -t mangle -D FORWARD -o ${veth} -j DROP 2>/dev/null || true
    ip6tables -t mangle -I FORWARD 1 -o ${veth} -j DROP
  '';
  networking.firewall.extraStopCommands = ''
    iptables -t mangle -D PREROUTING -i ${veth} -m conntrack ! --ctstate ESTABLISHED,RELATED -j DROP 2>/dev/null || true
    iptables -t mangle -D FORWARD -i ${veth} -j DROP 2>/dev/null || true
    iptables -t mangle -D FORWARD -o ${veth} -j DROP 2>/dev/null || true
    ip6tables -t mangle -D PREROUTING -i ${veth} -j DROP 2>/dev/null || true
    ip6tables -t mangle -D FORWARD -i ${veth} -j DROP 2>/dev/null || true
    ip6tables -t mangle -D FORWARD -o ${veth} -j DROP 2>/dev/null || true
  '';

  systemd.network.networks."05-ve-gitea28" = lib.mkIf config.systemd.network.enable {
    matchConfig.Name = veth;
    linkConfig.Unmanaged = true;
  };

  containers.gitea28 = {
    nixpkgs = inputs.nixpkgs-stable;
    autoStart = false;
    privateNetwork = true;
    inherit hostAddress localAddress;
    config = { config, pkgs, lib, ... }: {
      system.stateVersion = "26.05";

      services.postgresql = {
        enable = true;
        package = pkgs.postgresql_17; # same major as the host (17.12): pg_restore of the host's pg_dump -Fc
        ensureUsers = [{ name = "gitea"; }];
      };

      services.gitea = {
        enable = true;
        package = lib.mkIf rollback pinnedGitea;
        appName = "akunito git (rehearsal)";
        lfs.enable = true;
        stateDir = if rollback then "/var/lib/gitea" else "/var/lib/gitea28";
        database = {
          type = "postgres";
          socket = "/run/postgresql";
          name = if rollback then "gitea" else "gitea28";
          createDatabase = false; # restored from the host dump (runbook R5), like the cutover
        };
        inherit settings;
      };

      systemd.services.gitea = {
        wantedBy = lib.mkForce [ ];
        after = [ "postgresql.service" ];
        requires = [ "postgresql.service" ];
      };

      networking.firewall = {
        enable = true;
        allowedTCPPorts = [ 3000 2223 ];
        extraCommands = ''
          iptables -A OUTPUT -o eth0 -m conntrack ! --ctstate ESTABLISHED,RELATED -j REJECT
          ip6tables -A OUTPUT -o eth0 -j REJECT
        '';
        extraStopCommands = ''
          iptables -D OUTPUT -o eth0 -m conntrack ! --ctstate ESTABLISHED,RELATED -j REJECT 2>/dev/null || true
          ip6tables -D OUTPUT -o eth0 -j REJECT 2>/dev/null || true
        '';
      };

      environment.systemPackages = [ config.services.gitea.package pkgs.git pkgs.git-lfs pkgs.curl pkgs.jq pkgs.iptables ];
    };
  };
}
