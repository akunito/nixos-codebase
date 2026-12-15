# Database Secrets Module
#
# Deploys database credentials from systemSettings to /etc/secrets/ directory
# for use by PostgreSQL, MariaDB, Redis, and PgBouncer.
#
# Secrets are passed through systemSettings (loaded from git-crypt encrypted
# secrets/domains.nix in the profile config).
#
# Configuration via systemSettings:
# - postgresqlServerEnable: Creates PostgreSQL user password files
# - mariadbServerEnable: Creates MariaDB user password files
# - redisServerEnable: Creates Redis password file
# - dbPlanePassword, dbLiftcraftPassword, dbMatrixPassword, dbMinifluxPassword: PostgreSQL passwords
# - dbNextcloudPassword: MariaDB password
# - redisServerPassword: Redis password

{ pkgs, lib, systemSettings, config, ... }:

let
  # Check if any database service or credential-dependent service is enabled
  anyDatabaseEnabled = (systemSettings.postgresqlServerEnable or false)
                    || (systemSettings.mariadbServerEnable or false)
                    || (systemSettings.redisServerEnable or false)
                    || (systemSettings.postfixRelayEnable or false);

in
lib.mkIf anyDatabaseEnabled {
  # Directory permissions live in system/security/secret-files.nix (AINF-503).

  # Deploy PostgreSQL password files
  # AINF-503 (2026-10-23): rendered by install.sh outside the store, see secret-files.nix.
  homelab.secretFiles = lib.mkMerge [
    # PostgreSQL passwords
    (lib.mkIf ((systemSettings.postgresqlServerEnable or false) && (systemSettings.dbPlanePassword or "") != "") {
      "db-plane-password" = {
        text = systemSettings.dbPlanePassword;
        mode = "0440";
        user = "root";
        group = "postgres";
      };
    })

    (lib.mkIf ((systemSettings.postgresqlServerEnable or false) && (systemSettings.dbLiftcraftPassword or "") != "") {
      "db-liftcraft-password" = {
        text = systemSettings.dbLiftcraftPassword;
        mode = "0440";
        user = "root";
        group = "postgres";
      };
    })

    (lib.mkIf ((systemSettings.postgresqlServerEnable or false) && (systemSettings.dbMatrixPassword or "") != "") {
      "db-matrix-password" = {
        text = systemSettings.dbMatrixPassword;
        mode = "0440";
        user = "root";
        group = "postgres";
      };
    })

    (lib.mkIf ((systemSettings.postgresqlServerEnable or false) && (systemSettings.dbMinifluxPassword or "") != "") {
      "db-miniflux-password" = {
        text = systemSettings.dbMinifluxPassword;
        mode = "0440";
        user = "root";
        group = "postgres";
      };
    })

    (lib.mkIf ((systemSettings.postgresqlServerEnable or false) && (systemSettings.dbLinkwardenPassword or "") != "") {
      "db-linkwarden-password" = {
        text = systemSettings.dbLinkwardenPassword;
        mode = "0440";
        user = "root";
        group = "postgres";
      };
    })

    (lib.mkIf ((systemSettings.postgresqlServerEnable or false) && (systemSettings.dbRyotPassword or "") != "") {
      "db-ryot-password" = {
        text = systemSettings.dbRyotPassword;
        mode = "0440";
        user = "root";
        group = "postgres";
      };
    })

    (lib.mkIf ((systemSettings.postgresqlServerEnable or false) && (systemSettings.dbBabybuddyPassword or "") != "") {
      "db-babybuddy-password" = {
        text = systemSettings.dbBabybuddyPassword;
        mode = "0440";
        user = "root";
        group = "postgres";
      };
    })

    (lib.mkIf ((systemSettings.postgresqlServerEnable or false) && (systemSettings.dbVaultwardenPassword or "") != "") {
      "db-vaultwarden-password" = {
        text = systemSettings.dbVaultwardenPassword;
        mode = "0440";
        user = "root";
        group = "postgres";
      };
    })

    (lib.mkIf ((systemSettings.postgresqlServerEnable or false) && (systemSettings.dbN8nPassword or "") != "") {
      "db-n8n-password" = {
        text = systemSettings.dbN8nPassword;
        mode = "0440";
        user = "root";
        group = "postgres";
      };
    })

    # MariaDB passwords
    (lib.mkIf ((systemSettings.mariadbServerEnable or false) && (systemSettings.dbNextcloudPassword or "") != "") {
      "db-nextcloud-password" = {
        text = systemSettings.dbNextcloudPassword;
        mode = "0440";
        user = "root";
        group = "mysql";
      };
    })

    # Redis password
    (lib.mkIf ((systemSettings.redisServerEnable or false) && (systemSettings.redisServerPassword or "") != "") {
      "redis-password" = {
        text = systemSettings.redisServerPassword;
        # Readers: redis prep-conf (ExecStartPre "+", root), redis-pre-backup-bgsave (root),
        # prometheus-redis-exporter (DynamicUser → LoadCredential in redis-server.nix). Was 0444 (AINF-473).
        mode = "0400";
        user = "root";
        group = "root";
      };
    })

    # SMTP2GO credentials for Postfix relay (SEC-DOCKER-SEC-001)
    (lib.mkIf ((systemSettings.postfixRelayEnable or false) && (systemSettings.postfixRelaySmtpUser or "") != "") {
      "smtp2go-credentials" = {
        text = "[mail.smtp2go.com]:2525 ${systemSettings.postfixRelaySmtpUser}:${systemSettings.postfixRelaySmtpPassword}";
        mode = "0600";
        user = "root";
        group = "root";
      };
    })
  ];
}
