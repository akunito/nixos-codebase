# Headscale — Self-hosted Tailscale Coordination Server
#
# Provides mesh VPN coordination for all Tailscale clients (phones, laptops, servers).
# Runs as a NixOS-native service (not Docker) on the VPS.
#
# Configuration:
#   systemSettings.headscaleEnable = true;
#   systemSettings.headscaleDomain = secrets.headscaleDomain;  # e.g., "headscale.example.com"
#   systemSettings.headscalePort = 8080;  # Internal port (nginx handles TLS on 443)
#   systemSettings.acmeEmail = secrets.acmeEmail;  # For Let's Encrypt certificate
#
# After deployment:
#   1. Import migrated database: cp /tmp/headscale-state-backup.sqlite3 /var/lib/headscale/db.sqlite3
#   2. Verify: headscale users list
#   3. Verify: headscale nodes list
#
# TLS: nginx reverse proxy with ACME (Let's Encrypt) when headscaleDomain is set.
# Database: SQLite at /var/lib/headscale/db.sqlite3 (migrated from old VPS Docker Headscale)

{ config, lib, pkgs, pkgs-unstable, systemSettings, ... }:

let
  domain = systemSettings.headscaleDomain or "";
  port = systemSettings.headscalePort or 8080;
  acmeEmail = systemSettings.acmeEmail or "admin@example.com";
  hasDomain = domain != "";

  # Generate extra DNS records from nginxLocalServices so Tailscale clients
  # resolve *.local.akunito.com directly (no split DNS query to pfSense needed).
  # This makes remote access work even when the phone can't reach pfSense.
  nginxLocalServices = systemSettings.nginxLocalServices or {};
  nginxLocalListenAddress = systemSettings.nginxLocalListenAddress or "";
  wildcardLocal = systemSettings.wildcardLocal or "";
  extraDnsRecords = lib.mapAttrsToList (name: _: {
    name = "${name}.${wildcardLocal}";
    type = "A";
    value = nginxLocalListenAddress;
  }) nginxLocalServices
  # Manually declared records (non-nginx services, e.g. Minecraft game ports).
  # Resolved by each client's MagicDNS locally — no pfSense query — so they
  # also work for ACL-restricted guest nodes that cannot reach 100.64.0.7:53.
  ++ (systemSettings.headscaleExtraDnsRecords or [ ]);
in
lib.mkIf (systemSettings.headscaleEnable or false) {
  services.headscale = {
    enable = true;
    package = pkgs-unstable.headscale; # unstable = current release (0.29.x); stable lags
    port = port;

    settings = {
      server_url = "https://${domain}";

      # Database — SQLite (simple, sufficient for <100 nodes)
      database = {
        type = "sqlite3";
        sqlite.path = "/var/lib/headscale/db.sqlite3";
      };

      # IP allocation for Tailscale clients
      prefixes = {
        v4 = "100.64.0.0/10";
        v6 = "fd7a:115c:a1e0::/48";
      };

      # DNS configuration pushed to clients
      dns = {
        # Upstream for every query that is not a tailnet/split/extra name, on every
        # accept-dns client. Pointing it at a tailnet node (pfSense 100.64.0.7, 2026-10-22..11-12)
        # makes that node's :53 an ACL requirement for every client AND a single point of failure
        # for all roaming DNS (2026-11-10: home WAN down = no public DNS on the hotspot). Keep it
        # public. Not used while a client has an exit node selected (its DNS goes to the exit node).
        nameservers.global = systemSettings.headscaleDnsGlobal or [ "1.1.1.1" "9.9.9.9" ];
        # Split DNS: resolve local domains via pfSense (fallback for non-VPS services)
        nameservers.split = systemSettings.headscaleDnsSplit or {};
        search_domains = systemSettings.headscaleDnsSearchDomains or [];
        magic_dns = true;
        base_domain = "tailnet.${domain}";
        # Push A records for VPS nginx-local services directly to all clients.
        # Clients resolve these locally — no DNS query to pfSense needed.
        # Records auto-generated from systemSettings.nginxLocalServices.
        extra_records = extraDnsRecords;
      };

      # DERP (relay) — self-hosted on VPS (removes dependency on Tailscale Inc's DERP)
      derp = {
        server = {
          enabled = true;
          region_id = 900;
          region_code = "custom";
          region_name = "VPS Self-Hosted";
          stun_listen_addr = "0.0.0.0:3478";
          automatically_add_embedded_derp_region = true;
        };
        urls = [ "https://controlplane.tailscale.com/derpmap/default" ]; # Keep as fallback
        auto_update_enabled = true;
        update_frequency = "24h";
      };

      # Logging
      log = {
        format = "text";
        level = systemSettings.headscaleLogLevel or "info";
      };

      # Metrics endpoint for Prometheus scraping (flat key — headscale v0.28 format)
      metrics_listen_addr = "127.0.0.1:9191";

      # Policy — ACL managed via database (headscale policy set --file)
      policy.mode = "database";
    } // lib.optionalAttrs ((systemSettings.headscaleNodeExpiry or "") != "") {
      # AINF-496: default key expiry for NON-tagged nodes (a lost phone stops being a LAN member).
      # Measured in 0.29.5 state.go: the default is re-applied at every (re-)registration, and
      # tailscaled re-registers on restart — so tag the servers (vps/nas/pfsense → tag:server,
      # tagged nodes never expire) and give the ACL tag:server rules BEFORE setting this.
      node.expiry = systemSettings.headscaleNodeExpiry;
    };
  };

  # === TLS termination via nginx + ACME (when domain is configured) ===
  services.nginx = lib.mkIf hasDomain {
    enable = true;
    recommendedProxySettings = true;
    recommendedTlsSettings = true;
    virtualHosts.${domain} = {
      forceSSL = true;
      enableACME = true;
      # AINF-489 (2026-10-23): this is the only vhost on the public IP. HSTS here. nginx's
      # add_header in a server block replaces the http-level set from grafana.nix, and the
      # NixOS gixy check refuses a config that silently drops X-Frame-Options — so re-declare
      # both parents. Headscale emits X-Frame-Options DENY + Referrer-Policy itself: hide the
      # upstream copies in the proxy location, otherwise the browser gets each header twice
      # (measured 2026-10-23: DENY + SAMEORIGIN together).
      extraConfig = ''
        add_header Strict-Transport-Security "max-age=63072000; includeSubDomains" always;
        add_header X-Frame-Options "DENY" always;
        add_header Referrer-Policy "no-referrer" always;
      '';
      # Fingerprinting surface not needed by any client: Swagger UI + OpenAPI spec, /version,
      # the browser enrolment pages and debug. Clients need /key /ts2021 /machine /register
      # /derp /derp/probe /bootstrap-dns (DNS fallback via our embedded DERP) — never block those.
      locations."~ ^/(swagger|version|apple|windows|debug)(/|$)" = {
        return = "404";
      };
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString port}";
        proxyWebsockets = true;
        extraConfig = ''
          proxy_hide_header X-Frame-Options;
          proxy_hide_header Referrer-Policy;
          # recommendedProxySettings sets proxy_read_timeout 60s; the DERP keepalive is 60 s + jitter,
          # so nginx cut /derp every 60 s (derp.Recv EOF + reconnect each minute, measured VPS 2026-10-27).
          proxy_read_timeout 1h;
          proxy_send_timeout 1h;
        '';
      };
    };
  };

  security.acme = lib.mkIf hasDomain {
    acceptTerms = true;
    defaults.email = acmeEmail;
  };

  # Firewall — port 80 (ACME challenge) + 443 (HTTPS) when nginx is active, otherwise raw port
  networking.firewall.allowedTCPPorts = if hasDomain then [ 80 443 ] else [ port ];
  # STUN/DERP relay port for self-hosted DERP server
  networking.firewall.allowedUDPPorts = [ 3478 ];

  # Headplane (web UI) — DISABLED for now (not tested, security not reviewed)
  # Use CLI only: headscale users list, headscale nodes list, headscale routes list
  # Re-evaluate Headplane after VPN migration is stable and security-audited

  # Prometheus scrape config for Headscale metrics
  services.prometheus.scrapeConfigs = [{
    job_name = "headscale";
    static_configs = [{
      targets = [ "127.0.0.1:9191" ];
      labels = { instance = "headscale"; };
    }];
  }];

  # AINF-499: the NixOS module sets StateDirectoryMode 0750 (group headscale); nothing else needs to
  # traverse /var/lib/headscale (restic's dump runs as root).
  systemd.services.headscale.serviceConfig.StateDirectoryMode = lib.mkForce "0700";

  environment.systemPackages = [ pkgs-unstable.headscale ];
}
