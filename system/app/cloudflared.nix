# Cloudflare Tunnel Service (Remotely Managed)
# Token stored at /etc/secrets/cloudflared-token
#
# Setup:
#   sudo mkdir -p /etc/secrets
#   echo 'YOUR_TUNNEL_TOKEN' | sudo tee /etc/secrets/cloudflared-token
#   sudo chmod 600 /etc/secrets/cloudflared-token
#   sudo chown cloudflared:cloudflared /etc/secrets/cloudflared-token

{ pkgs, lib, systemSettings, ... }:

let
  cloudflared = import ./cloudflared-bin.nix { inherit pkgs; };
in
lib.mkIf (systemSettings.cloudflaredEnable or false) {
  environment.systemPackages = [ cloudflared ];

  users.users.cloudflared = {
    isSystemUser = true;
    group = "cloudflared";
  };
  users.groups.cloudflared = {};

  systemd.services.cloudflared = {
    description = "Cloudflare Tunnel";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "simple";
      User = "cloudflared";
      Group = "cloudflared";
      ExecStart = "${cloudflared}/bin/cloudflared tunnel --no-autoupdate run --token-file /etc/secrets/cloudflared-token";
      Restart = "on-failure";
      RestartSec = "5s";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      ReadOnlyPaths = [ "/etc/secrets/cloudflared-token" ];
      # AINF-499 (2026-10-23): systemd-analyze security was 8.3 EXPOSED. Go runtime needs
      # setrlimit at start (so no ~@resources) and QUIC/link-local/netlink sockets (so keep
      # AF_INET6 + AF_NETLINK). CapEff was already 0. ProcSubset/ProtectProc left out.
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" "AF_NETLINK" ];
      RestrictNamespaces = true;
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" "~@privileged" ];
      UMask = "0077";
    };
  };
}
