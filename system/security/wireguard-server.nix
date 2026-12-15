# WireGuard Server — Point-to-Point Backup Tunnel (VPS <-> pfSense)
#
# Provides a backup VPN tunnel between VPS and home LAN via pfSense.
# This is a fallback path if Tailscale/Headscale goes down.
#
# Configuration:
#   systemSettings.wireguardServerEnable = true;
#   systemSettings.wireguardServerPort = 51820;
#   systemSettings.wireguardServerIp = "172.26.5.155/24";
#   systemSettings.wireguardServerPrivateKeyFile = "/etc/secrets/wireguard/private.key";
#   systemSettings.wireguardServerPeers = [{
#     publicKey = "...";           # pfSense WG public key (from secrets)
#     presharedKeyFile = "/etc/secrets/wireguard/psk.key";  # Optional PresharedKey file
#     allowedIPs = [ "192.168.8.0/24" "172.26.5.1/32" ];
#     persistentKeepalive = 25;
#     name = "pfsense";            # Optional: friendly_name label in the metrics
#   }];
#
# Setup:
#   1. Copy private key from old VPS: grep PrivateKey wg0.conf | awk '{print $3}'
#   2. Save to /etc/secrets/wireguard/private.key (chmod 600)
#   3. Update pfSense WireGuard peer endpoint to new VPS IP
#   4. Verify: wg show

{ config, lib, pkgs, systemSettings, ... }:

let
  port = systemSettings.wireguardServerPort or 51820;
  tunnelIp = systemSettings.wireguardServerIp or "172.26.5.155/24";
  privateKeyFile = systemSettings.wireguardServerPrivateKeyFile or "/etc/secrets/wireguard/private.key";
  peers = systemSettings.wireguardServerPeers or [];
  # Only public keys + names: the exporter maps pubkey -> friendly_name from "# friendly_name" comments
  # in a wg-style file (it 500s on a [Peer] without AllowedIPs, measured 2026-10-29); the real wg0 config never reaches the store.
  exporterPeerNames = pkgs.writeText "wg0-peer-names.conf" (lib.concatMapStrings (peer: ''
    [Peer]
    PublicKey = ${peer.publicKey}
    AllowedIPs = ${lib.concatStringsSep ", " (peer.allowedIPs or [ "192.168.8.0/24" ])}
    # friendly_name = ${peer.name or "unnamed"}
  '') peers);
in
lib.mkIf (systemSettings.wireguardServerEnable or false) {
  networking.wireguard.interfaces.wg0 = {
    listenPort = port;
    privateKeyFile = privateKeyFile;
    ips = [ tunnelIp ];

    # MTU tuning — multiple encapsulation layers reduce effective MTU (NET-AUDIT-05)
    mtu = 1420;

    peers = map (peer: {
      publicKey = peer.publicKey;
      allowedIPs = peer.allowedIPs or [ "192.168.8.0/24" ];
      persistentKeepalive = peer.persistentKeepalive or 25;
    }
    // lib.optionalAttrs (peer ? presharedKeyFile) {
      presharedKeyFile = peer.presharedKeyFile;
    }) peers;
  };

  # Firewall — allow the WireGuard port. AINF-497 (2026-10-23): trusting wg0 wholesale let anyone
  # holding pfSense's key+PSK (config.xml backups) reach every listener on the VPS with no ACL; the
  # tunnel is a backup path (conntrack on the VPS showed zero wg0 flows besides pfSense's gateway
  # pings), so profiles switch wireguardServerTrustInterface off and list the ports the LAN really
  # needs over it (ssh for recovery, tailscale 41641/udp for direct paths). ICMP stays allowed.
  networking.firewall.allowedUDPPorts = [ port ];
  networking.firewall.trustedInterfaces = lib.optional (systemSettings.wireguardServerTrustInterface or true) "wg0";
  networking.firewall.interfaces.wg0 = lib.mkIf (!(systemSettings.wireguardServerTrustInterface or true)) {
    allowedTCPPorts = systemSettings.wireguardServerAllowedTCPPorts or [ ];
    allowedUDPPorts = systemSettings.wireguardServerAllowedUDPPorts or [ ];
  };

  # AINF-500 (2026-11-03): second barrier behind pfSense's WG_VPS rules. Any process could
  # `curl --interface wg0` past the Headscale ACL (measured: pfSense :443, NAS :22/:2049, DESK :22);
  # only replies, tailscaled's direct path (41641) and the gateway ping leave on wg0 now.
  networking.firewall.extraCommands = lib.mkIf (systemSettings.wireguardServerEgressFilter or false) ''
    for ipt in iptables ip6tables; do
      $ipt -N nixos-wg0-egress 2>/dev/null || true
      $ipt -F nixos-wg0-egress
      $ipt -D OUTPUT -o wg0 -j nixos-wg0-egress 2>/dev/null || true
      $ipt -I OUTPUT -o wg0 -j nixos-wg0-egress
      $ipt -A nixos-wg0-egress -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
      $ipt -A nixos-wg0-egress -p udp --dport 41641 -j RETURN
      $ipt -A nixos-wg0-egress -p udp --sport 41641 -j RETURN
    done
    iptables -A nixos-wg0-egress -p icmp --icmp-type echo-request -d ${systemSettings.wireguardServerGateway or "172.26.5.1"} -j RETURN
    iptables -A nixos-wg0-egress -j REJECT
    ip6tables -A nixos-wg0-egress -j REJECT
  '';
  networking.firewall.extraStopCommands = lib.mkIf (systemSettings.wireguardServerEgressFilter or false) ''
    for ipt in iptables ip6tables; do
      $ipt -D OUTPUT -o wg0 -j nixos-wg0-egress 2>/dev/null || true
      $ipt -F nixos-wg0-egress 2>/dev/null || true
      $ipt -X nixos-wg0-egress 2>/dev/null || true
    done
  '';

  # IP forwarding for routing through the tunnel
  boot.kernel.sysctl = {
    "net.ipv4.ip_forward" = 1;
  };

  environment.systemPackages = [ pkgs.wireguard-tools ];

  # Tunnel metrics (wireguard_latest_handshake_delay_seconds{friendly_name}, sent/received bytes).
  # 2026-10-29: the dashboard and the wireguard_alerts rules read metrics nothing produced, so the
  # alerts could never fire. Interface state comes from node_network_info{device="wg0"} (node_network_up
  # is always 0: WireGuard reports operstate "unknown").
  services.prometheus.exporters.wireguard = lib.mkIf (systemSettings.wireguardServerMetricsEnable or false) {
    enable = true;
    listenAddress = "127.0.0.1";
    interfaces = [ "wg0" ];
    latestHandshakeDelay = true;
    wireguardConfig = "${exporterPeerNames}";
  };
}
