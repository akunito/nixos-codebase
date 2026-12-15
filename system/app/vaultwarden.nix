# Vaultwarden — Self-hosted Bitwarden-compatible password manager
#
# NixOS native service with PostgreSQL backend.
# Accessible via Cloudflare Tunnel (vault.akunito.com) and
# Tailscale (vault.local.akunito.com via nginx-local).
#
# Configuration:
#   systemSettings.vaultwardenEnable = true;
#   systemSettings.vaultwardenDomain = "vault.akunito.com";
#   systemSettings.vaultwardenPort = 8222;
#   systemSettings.dbVaultwardenPassword = "<from secrets>";
#   systemSettings.vaultwardenAdminToken = "<from secrets>";
#
# PostgreSQL database "vaultwarden" must be in postgresqlServerDatabases.
# Password file at /etc/secrets/db-vaultwarden-password (deployed by database-secrets.nix).

{ config, lib, pkgs, pkgs-unstable, systemSettings, ... }:

let
  port = systemSettings.vaultwardenPort or 8222;
  domain = systemSettings.vaultwardenDomain or "";
  adminToken = systemSettings.vaultwardenAdminToken or "";
  dbPassword = systemSettings.dbVaultwardenPassword or "";

  # Falls back to the historic "vault@<domain>", which resolves to a SUBDOMAIN
  # sender (vault@vault.akunito.com). That does currently relay, but SMTP2GO
  # verifies domains, so an apex address is the safer choice — set
  # vaultwardenSmtpFrom in the profile.
  smtpFromRaw = systemSettings.vaultwardenSmtpFrom or "";
  smtpFrom = if smtpFromRaw != "" then smtpFromRaw else "vault@${domain}";
in
lib.mkIf (systemSettings.vaultwardenEnable or false) {
  services.vaultwarden = {
    enable = true;
    dbBackend = "postgresql";

    # Pinned to pkgs-unstable: nixos-25.11 still ships 1.36.0, but 1.37.0 is
    # REQUIRED for Bitwarden clients >= 2026.7.0 (upstream release note) and
    # fixes 10 advisories, incl. icon-endpoint SSRF and unauthenticated
    # WebSocket flooding. Both packages must move together — webVaultPackage
    # otherwise defaults to stable's web vault (2026.4.1 vs 2026.6.4).
    # Do NOT revert this pin: 1.37 migrates the Postgres schema on first start.
    package = pkgs-unstable.vaultwarden;
    webVaultPackage = pkgs-unstable.vaultwarden.webvault;
    environmentFile = "/etc/secrets/vaultwarden.env";

    config = {
      # Domain for links in emails and FIDO2
      DOMAIN = if domain != "" then "https://${domain}" else "";

      # Bind to localhost only (Cloudflare Tunnel + nginx-local handle external access)
      ROCKET_ADDRESS = "127.0.0.1";
      ROCKET_PORT = port;

      # DATABASE_URL (password) and ADMIN_TOKEN come from environmentFile — `config`
      # is rendered into a world-readable /nix/store env file (AINF-503, measured 2026-10-23).

      # Security: disable public signups, allow admin invitations
      SIGNUPS_ALLOWED = false;
      INVITATIONS_ALLOWED = true;

      # Admin panel (/admin): token in the environmentFile.

      # Email via local Postfix relay
      SMTP_HOST = "127.0.0.2"; # host-only postfix listener (AINF-493): 127.0.0.1 now relays only the container senders
      SMTP_PORT = 25;
      SMTP_SECURITY = "off";
      SMTP_FROM = smtpFrom;
      SMTP_FROM_NAME = "Vaultwarden";

      # WebSocket notifications (for live sync)
      WEBSOCKET_ENABLED = true;

      # Logging
      LOG_LEVEL = "info";

      # Rate limiting
      LOGIN_RATELIMIT_MAX_BURST = 10;
      LOGIN_RATELIMIT_SECONDS = 60;
    };
  };

  # AINF-529 (2026-11-05): ADMIN_TOKEN is an argon2id PHC string, never the plaintext token. Single quotes keep
  # systemd's EnvironmentFile parser off the `$` fields (Vaultwarden wiki: quote the PHC in env files).
  assertions = [{
    assertion = lib.hasPrefix "$argon2id$" adminToken;
    message = "vaultwardenAdminToken must be an argon2id PHC string (echo -n TOKEN | argon2 SALT -id -t 3 -k 65540 -p 4 -e), not the plaintext token (AINF-529).";
  }];

  # The env file is outside the store, so a token change alone would not restart the unit (old token stays live).
  # Only a hash of the PHC lands in the store.
  systemd.services.vaultwarden.restartTriggers = [ (builtins.hashString "sha256" adminToken) ];

  # Rendered by install.sh outside the store (system/security/secret-files.nix).
  homelab.secretFiles."vaultwarden.env" = {
    text = ''
      DATABASE_URL=postgresql://vaultwarden:${dbPassword}@localhost/vaultwarden
      ADMIN_TOKEN='${adminToken}'
    '';
    mode = "0400";
    user = "root";
    group = "root";
  };
}
