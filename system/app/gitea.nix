# Gitea — self-hosted git for PRIVATE projects (AINF, 2026-10-15)
#
# NixOS native service, Tailscale-only: web UI through nginx-local
# (https://gitea.local.akunito.com), git over Gitea's built-in SSH server on
# port 2223. Never published through Cloudflare. When to use it vs GitHub:
# docs/akunito/infrastructure/services/gitea.md.
#
# Database: PostgreSQL over the unix socket with peer auth (OS user gitea ->
# role gitea), so there is no password to keep in secrets. The module's
# createDatabase adds gitea to ensureDatabases/ensureUsers; the profile also
# lists the DB in postgresqlServerDatabases so database-backup dumps it.
# Repos + LFS + avatars live in the state dir (in the restic "services" set).
#
# AINF-638 (2026-12-03): state dir and DB come from giteaStateDir/giteaDbName. A major upgrade gets a NEW dir + DB
# (copy, then migrate the copy), the old pair stays untouched for rollback (docs/akunito/plans/gitea-28-migration*.md).
# createDatabase only for the default "gitea": the module asserts DB name == user when it creates the DB.
# A non-default state dir refuses to start until the migration wrote <stateDir>/.migration-ready, so a deploy that
# lands before the data copy fails loudly instead of initialising an empty instance.
# giteaMirrorEnable = false sets [mirror] ENABLED=false: no push-mirror sync at all (28.4.0 services/mirror/queue.go
# :40,61 and the cron) — used for the first start after a migration, before the copy is verified.
#
# SSH binds 0.0.0.0 on purpose: binding the Tailscale IP fails at boot when
# gitea starts before tailscaled has the address. Port 2223 is NOT in the
# public firewall; only the trusted interfaces (tailscale0, wg0) reach it.
#
# Configuration:
#   systemSettings.giteaEnable = true;
#   systemSettings.giteaDomain = "gitea.local.akunito.com";
#   systemSettings.giteaPort = 3012;      # HTTP, 127.0.0.1 only
#   systemSettings.giteaSshPort = 2223;  # NOT 2222: the former public initrd LUKS SSH port (removed 2026-10-25, AINF-510)
#   systemSettings.giteaMailFrom = "git@akunito.com";  # "" = no mail
#   systemSettings.giteaPackagePin = true;  # gitea PACKAGE from flake input nixpkgs-gitea (1.27.3)
#   systemSettings.giteaStateDir = "/var/lib/gitea";  giteaDbName = "gitea";  giteaMirrorEnable = true;
#
# giteaPackagePin (2026-12-02): nixpkgs-stable 8c5f4a7 ships gitea 28.4.0, and 28.x carries forward-only DB
# migrations; that upgrade is AINF-638 (docs/akunito/plans/gitea-28-migration.md). Only the package is pinned: the
# system's module is used with it. The 28 module differs from the 1.27 one only in options (DOMAIN removed + an
# assertion, ROOT_URL nullable, DISABLE_REGISTRATION default true; diffed 2026-12-02, no preStart/serviceConfig
# change), we set ROOT_URL and DISABLE_REGISTRATION ourselves, and 1.27.3 replaces DOMAIN with the ROOT_URL host
# (modules/setting/server.go:245-249). So DOMAIN is set only while the module still declares it: on a 28 module
# app.ini loses that one line (gitea restarts once at that lock bump), on a 1.27 module nothing changes.
# 1.27.3 gets no more security fixes (no 1.27.4).

{ config, lib, pkgs, options, inputs, systemSettings, ... }:

let
  domain = systemSettings.giteaDomain or "";
  port = systemSettings.giteaPort or 3012;
  sshPort = systemSettings.giteaSshPort or 2223;
  mailFrom = systemSettings.giteaMailFrom or "";
  pin = systemSettings.giteaPackagePin or false;
  stateDir = systemSettings.giteaStateDir or "/var/lib/gitea";
  dbName = systemSettings.giteaDbName or "gitea";
  mirrorEnable = systemSettings.giteaMirrorEnable or true;
  moduleHasDomain = (options.services.gitea.settings.type.getSubOptions [ ]).server ? DOMAIN;
in
lib.mkIf (systemSettings.giteaEnable or false) {
  assertions = lib.optional pin {
    assertion = lib.versions.majorMinor config.services.gitea.package.version == "1.27";
    message = "giteaPackagePin: nixpkgs-gitea yields gitea ${config.services.gitea.package.version}, the pin is for 1.27.x. Moving Gitea = AINF-638 (docs/akunito/plans/gitea-28-migration.md), not an input bump.";
  };

  # AINF-505: this host reaches its own Gitea over loopback (no tailscaled/DNS/ACL on the path) while every
  # node keeps the same origin URL and the same known_hosts entry (HostKeyAlias). Merged with sshd.nix's
  # programs.ssh.extraConfig (types.lines).
  programs.ssh.extraConfig = ''
    Host ${domain}
      HostName 127.0.0.1
      Port ${toString sshPort}
      HostKeyAlias ${domain}
  '';

  services.gitea = {
    enable = true;
    package = lib.mkIf pin inputs.nixpkgs-gitea.legacyPackages.${pkgs.stdenv.hostPlatform.system}.gitea;
    appName = "akunito git";
    lfs.enable = true;
    inherit stateDir;

    database = {
      type = "postgres";
      socket = "/run/postgresql";
      name = dbName;
      createDatabase = dbName == "gitea";
    };

    settings = {
      server = lib.optionalAttrs moduleHasDomain { DOMAIN = domain; } // {
        ROOT_URL = "https://${domain}/";
        PROTOCOL = "http";
        HTTP_ADDR = "127.0.0.1";
        HTTP_PORT = port;
        START_SSH_SERVER = true;
        BUILTIN_SSH_SERVER_USER = "git";
        SSH_DOMAIN = domain;
        SSH_LISTEN_HOST = "0.0.0.0";
        SSH_LISTEN_PORT = sshPort;
        SSH_PORT = sshPort;
        # AINF-505 phase 0 (2026-10-24): an ed25519 host key next to the RSA-4096 one. Gitea generates a
        # missing key file at startup (relative to APP_DATA_PATH). Both are pinned fleet-wide by
        # system/security/gitea-client.nix (programs.ssh.knownHosts) — add a key HERE first, deploy, then pin.
        SSH_SERVER_HOST_KEYS = "ssh/gitea.rsa,ssh/gitea.ed25519";
        LANDING_PAGE = "login";
      };
      service = {
        DISABLE_REGISTRATION = true;
        REQUIRE_SIGNIN_VIEW = true;
        DEFAULT_KEEP_EMAIL_PRIVATE = true;
      };
      repository = {
        DEFAULT_PRIVATE = "private";
        FORCE_PRIVATE = true;
        DEFAULT_BRANCH = "main";
        DEFAULT_PUSH_CREATE_PRIVATE = true;
        ENABLE_PUSH_CREATE_USER = true; # `git push` to a new path creates the repo
      };
      session.COOKIE_SECURE = true;
      security.LOGIN_REMEMBER_DAYS = 30;
      # Pocket ID login (auth source "pocketid", stored in the DB, created with
      # `gitea admin auth add-oauth` — see the service doc). Password login stays.
      # Auto-registration OFF on purpose: its branch in routers/web/auth/oauth.go
      # (v1.25.5) checks only ALLOW_ONLY_INTERNAL_REGISTRATION, not
      # DISABLE_REGISTRATION, so every Pocket ID user (family and friends too)
      # could get an account. Linking instead attaches
      # the OIDC identity to whoever is signed in, or via the link page after a
      # one-time password login.
      oauth2_client = {
        ENABLE_AUTO_REGISTRATION = false;
        ACCOUNT_LINKING = "login";
        USERNAME = "preferred_username";
        OPENID_CONNECT_SCOPES = "email profile";
        UPDATE_AVATAR = false;
      };
      openid = {
        ENABLE_OPENID_SIGNIN = false;
        ENABLE_OPENID_SIGNUP = false;
      };
      # No runners exist; enabling Actions would only show a dead tab.
      actions.ENABLED = false;
      "cron.update_checker".ENABLED = false;
      log.LEVEL = "Warn";
      mirror = lib.mkIf (!mirrorEnable) { ENABLED = false; };
      mailer = if mailFrom == "" then { ENABLED = false; } else {
        ENABLED = true;
        PROTOCOL = "smtp";
        SMTP_ADDR = "127.0.0.2"; # host-only postfix listener (AINF-493): 127.0.0.1 now relays only the container senders
        SMTP_PORT = 25;
        FROM = mailFrom;
      };
    };
  };

  systemd.services.gitea = {
    after = [ "postgresql.service" ];
    requires = [ "postgresql.service" ];
    preStart = lib.mkIf (stateDir != "/var/lib/gitea") (lib.mkBefore ''
      [ -e '${stateDir}/.migration-ready' ] || { echo "gitea: ${stateDir}/.migration-ready missing — data not migrated, refusing to start" >&2; exit 1; }
    '');
  };

  environment.systemPackages = [ config.services.gitea.package ];
}
