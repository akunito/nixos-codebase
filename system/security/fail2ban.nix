{ lib, pkgs, systemSettings, ... }:

let
  sshPort = toString (systemSettings.sshPort or 22);
  # Dynamic home WAN IP (Orange PL changes it, a hard-coded /32 went stale 2026-10-24 and then covered a stranger):
  # ignore an IP only while it is the current endpoint of the WG peer that owns `allowedIp` (pfSense) with a fresh
  # handshake. WireGuard moves a peer's endpoint only after an authenticated packet → nobody can make himself ignored
  # without the peer's key. Never `wg show dump` (prints the private key). Exit 0 = ignore (fail2ban semantics).
  wgPeer = systemSettings.fail2banIgnoreWgPeerEndpoint or null;
  ignoreWg = pkgs.writeShellScript "f2b-ignore-wg-peer" ''
    ip=$1; wg=${pkgs.wireguard-tools}/bin/wg; i=${wgPeer.interface or "wg0"}
    peer=$($wg show "$i" allowed-ips | ${pkgs.gawk}/bin/awk -v a="${wgPeer.allowedIp or ""}" '{for(n=2;n<=NF;n++) if($n==a){print $1; exit}}')
    [ -n "$peer" ] || exit 1
    ep=$($wg show "$i" endpoints | ${pkgs.gawk}/bin/awk -v p="$peer" '$1==p{print $2}')
    host=''${ep%:*}; host=''${host#[}; host=''${host%]}
    [ -n "$host" ] && [ "$host" = "$ip" ] || exit 1
    hs=$($wg show "$i" latest-handshakes | ${pkgs.gawk}/bin/awk -v p="$peer" '$1==p{print $2}')
    [ -n "$hs" ] && [ "$hs" -gt 0 ] && [ $(( $(${pkgs.coreutils}/bin/date +%s) - hs )) -lt 180 ] && exit 0
    exit 1
  '';
  # AINF-471: the NixOS module sets DEFAULT backend = systemd, which ignores `logpath`.
  # nginx access lines never reach the journal (only error_log stderr does), so the
  # access-log jails need a file backend. pyinotify is not in fail2ban's closure
  # (measured 2026-10-22), so "auto" would fall back to polling anyway: say it.
  # Off by default: a host without /var/log/nginx/access.log makes fail2ban refuse to start.
  accessLogJails = systemSettings.fail2banNginxAccessLogJails or false;
in

{
  services.fail2ban = {
    enable = systemSettings.fail2banEnable or false;

    # Global settings
    maxretry = 5;               # Number of failures before banning
    ignoreIP = [
      "127.0.0.1/8"               # localhost (also every Cloudflare Tunnel request: cloudflared → nginx on loopback)
      "::1/128"                   # IPv6 localhost
      "172.26.5.0/24"             # WG tunnel subnet (pfSense 172.26.5.1, VPS wg0)
      "172.26.5.1/32"             # WG pfsense
      "fd86:ea04:1111::1/128"     # WG pfsense ipv6
      "172.26.3.155/16"           # WG server network
      "fd86:ea04:1111::155/64"    # WG server IPv6 network
      "192.168.8.0/24"            # home LAN
      "192.168.8.96/32"           # DESK (primary)
      "192.168.8.97/32"           # DESK (bond)
      "192.168.8.92/32"           # LAPTOP_X13 (primary)
      "192.168.8.93/32"           # LAPTOP_X13 (alt)
      "192.168.20.96/32"          # DESK (VLAN 100 / storage bond)
      "192.168.20.0/24"           # Storage VLAN subnet
    ]
    # Tailscale CGNAT range — prevent VPN connections from being banned
    ++ lib.optionals (systemSettings.tailscaleEnable or false) [
      "100.64.0.0/10"             # Tailscale CGNAT range
    ]
    # Per-host extras, e.g. the VPS's own public IP (its tailscaled/headscale clients hairpin through nginx: 34k lines/5 days).
    ++ (systemSettings.fail2banExtraIgnoreIP or [ ]);
    bantime = "24h";            # Ban duration
    bantime-increment = {
      enable = true; # Enable increment of bantime after each violation
      multipliers = "1 2 4 8 16 32 64";
      maxtime = "168h"; # Do not ban for more than 1 week
      overalljails = true; # Calculate the bantime based on all the violations
    };

    jails = lib.optionalAttrs (wgPeer != null) {
      # runs only when a failregex matched, cached per IP for 60 s
      DEFAULT.settings = {
        ignorecommand = "${ignoreWg} <ip>";
        ignorecache = ''key="<ip>", max-count=200, max-time=60'';
      };
    } // {
      # Not blind on OpenSSH 10: fail2ban's "+" in journalmatch is OR, so _SYSTEMD_UNIT=sshd.service
      # already includes the sshd-session lines, and filter.d/sshd.conf (1.1.0) has _daemon = sshd(?:-session)?.
      # fail2ban-regex systemd-journal on VPS_PROD 2026-10-22: 144846 lines read, 1 failure since 10-06
      # (sshd is VPN-only there, and every VPN source is in ignoreIP). logpath is ignored by the systemd backend.
      sshd = {
        settings = {
          enabled = true;
          port = "ssh,${sshPort}";
          filter = "sshd[mode=aggressive]";
          findtime = "600";
          maxretry = 3;
          logpath = "/var/log/auth.log";
        };
      };

      nginx-botsearch = {
        settings = {
          enabled = true;
          port = "http,https";
          filter = "nginx-botsearch";
          findtime = "600";
          maxretry = 5;
          logpath = "/var/log/nginx/access.log";
        } // lib.optionalAttrs accessLogJails {
          backend = "polling";
        };
      };

      # Reads the journal (systemd backend): NixOS nginx logs `error_log stderr`, which lands in
      # _SYSTEMD_UNIT=nginx.service, so /var/log/nginx/error.log stays empty and logpath is unused.
      nginx-http-auth = {
        settings = {
          enabled = true;
          port = "http,https";
          filter = "nginx-http-auth";
          findtime = "600";
          maxretry = 5;
          logpath = "/var/log/nginx/error.log";
        };
      };

      gitea = {
        settings = {
          enabled = systemSettings.fail2banGiteaJailEnable or false;
          port = "http,https,3000";
          filter = "gitea";
          findtime = "600";
          maxretry = 5;
          logpath = "/var/log/gitea/gitea.log";
        };
      };
    }
    // lib.optionalAttrs accessLogJails {
      # nginx-botsearch only knows webmail/phpmyadmin/wordpress/cgi-bin. This covers what scanners
      # actually send (VPS_PROD access.log 10-18..10-22: 3669 hits, 100 IPs; /.env, /.git, phpunit
      # eval-stdin, cgi-bin traversal, proxy probes "GET http://…"/"CONNECT host:port") on a 4xx only.
      # No generic \.php: Nextcloud's /ocs/v2.php 404s matched 24×/5 days from our own clients.
      nginx-scanner = {
        filter.Definition = {
          failregex = ''^<HOST> \- \S+ \[\] "[A-Z]+ (?:\S*(?:/\.(?:env|git|aws|svn|hg|ssh|DS_Store|htaccess|htpasswd|vscode)|phpunit|eval-stdin|/cgi-bin/|/wp-(?:admin|login|content|includes|config)|/xmlrpc\.php|/phpinfo|/phpmyadmin|/containers/json|/actuator|/boaform|/HNAP1|/owa/|/autodiscover|/index\.php)\S*|https?://\S+|[^/"\s]+:\d+) [^"]*" (?:400|403|404|405|444) .+$'';
          ignoreregex = "";
          datepattern = ''^[^\[]*\[({DATE})'';
        };
        settings = {
          port = "http,https";
          backend = "polling";
          findtime = "3600";
          maxretry = 3;
          logpath = "/var/log/nginx/access.log";
        };
      };
    }
    // lib.optionalAttrs (systemSettings.fail2banRecidiveEnable or false) {
      # Repeat offenders across all jails: all ports for a week. The filter's journalmatch
      # (_SYSTEMD_UNIT=fail2ban.service) reads our own Ban lines, fail2ban logs to SYSLOG = journal.
      recidive = {
        settings = {
          filter = "recidive";
          banaction = "%(banaction_allports)s";
          bantime = "1w";
          findtime = "1d";
          maxretry = 3;
        };
      };
    };
  };
}
