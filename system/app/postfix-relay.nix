# Native Postfix Relay via SMTP2GO
#
# Provides local SMTP relay for VPS services (Grafana alerts, msmtp, Docker apps).
# Relays outbound via SMTP2GO with SASL authentication.
#
# AINF-493 (2026-10-23), measured gotcha: rootless docker (slirp4netns) delivers every
# container->10.0.2.2 connection on the host with source 127.0.0.1, so `mynetworks = 127.0.0.0/8`
# made all ~27 containers trusted relays (any sender, any recipient, SPF/DKIM-valid via smtp2go).
# Split loopback instead: host senders (alertmanager, grafana, msmtp) talk to 127.0.0.2 and are
# trusted; containers can only reach 127.0.0.1 (10.0.2.2 maps there, nothing else is bound) and
# may relay only with a sender listed in postfixRelayContainerSenders, rate-limited by anvil
# (smtpd_client_message_rate_limit; mynetworks are exempt by default). Measured gotcha (first
# deploy, 2026-10-23 23:06): bind(127.0.0.2) works on lo without an extra address, but Postfix
# checks inet_interfaces against the configured interface addresses — "postalias: fatal: parameter
# inet_interfaces: no local interface found for 127.0.0.2" took postfix down until
# `ip addr add 127.0.0.2/32 dev lo` — hence the lo address below and the ordering on postfix-setup.
# `postfixRelayExtraNetworks` stays for profiles that still need a trusted network. Port 25 is NOT
# in allowedTCPPorts.
# SMTP2GO credentials deployed to /etc/secrets/ via database-secrets.nix (SEC-DOCKER-SEC-001).
# The preStart copies to /var/lib/postfix/conf/ (writable) and runs postmap there.

{ pkgs, lib, systemSettings, config, ... }:

lib.mkIf (systemSettings.postfixRelayEnable or false) {
  services.postfix = {
    enable = true;
    settings.main = {
      myhostname = config.networking.hostName;
      # IPv4 only: the VPS has no ::1 on lo (IPv6 disabled) and Postfix rejects an inet_interfaces
      # entry it cannot find ("no local interface found for ::1", 2026-10-23 23:08).
      inet_interfaces = "127.0.0.1, 127.0.0.2";
      inet_protocols = "ipv4";
      # 127.0.0.2 = host-only (containers cannot reach it); 127.0.0.1 = containers (and any host
      # client still pointed at it, which then needs an allow-listed sender).
      mynetworks = [ "127.0.0.2/32" ]
        ++ (systemSettings.postfixRelayExtraNetworks or []);
      smtpd_relay_restrictions = "permit_mynetworks, check_sender_access hash:/var/lib/postfix/conf/container_senders, reject_unauth_destination";
      smtpd_client_message_rate_limit = toString (systemSettings.postfixRelayClientMessageRateLimit or 60);
      anvil_rate_time_unit = "3600s";
      relayhost = [ "[mail.smtp2go.com]:2525" ];
      smtp_sasl_auth_enable = "yes";
      # SEC-DOCKER-SEC-001: Credentials sourced from /etc/secrets/ (0600 root:root),
      # copied to writable /var/lib/postfix/conf/ for postmap hash generation.
      smtp_sasl_password_maps = "hash:/var/lib/postfix/conf/sasl_passwd";
      smtp_sasl_security_options = "noanonymous";
      smtp_tls_security_level = "encrypt";
      # AINF-493 (2026-10-23): VRFY answered 252 for local users to every container.
      disable_vrfy_command = "yes";
    };
  };

  # Host-only loopback alias for the trusted SMTP clients (see header). /32 so it does not
  # shadow 127.0.0.1/8; postfix-setup must see it before it validates inet_interfaces.
  networking.interfaces.lo.ipv4.addresses = [ { address = "127.0.0.2"; prefixLength = 32; } ];
  systemd.services.postfix-setup = {
    after = [ "network-addresses-lo.service" ];
    wants = [ "network-addresses-lo.service" ];
  };

  # Copy credential from /etc/secrets/ to writable postfix conf dir and generate hash map.
  # /etc/secrets/ is read-only on NixOS; /var/lib/postfix/conf/ is writable by postfix.
  systemd.services.postfix.preStart = lib.mkAfter ''
    cp /etc/secrets/smtp2go-credentials /var/lib/postfix/conf/sasl_passwd
    chmod 0600 /var/lib/postfix/conf/sasl_passwd
    ${pkgs.postfix}/bin/postmap /var/lib/postfix/conf/sasl_passwd
    cat > /var/lib/postfix/conf/container_senders <<'EOF'
${lib.concatMapStrings (s: "${s} OK\n") (systemSettings.postfixRelayContainerSenders or [ ])}EOF
    ${pkgs.postfix}/bin/postmap /var/lib/postfix/conf/container_senders
  '';
}
