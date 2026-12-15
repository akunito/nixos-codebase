# PgBouncer Connection Pooler Module
#
# Configures PgBouncer for PostgreSQL connection pooling.
# Reduces connection overhead and improves performance for apps with many short-lived connections.
#
# Features:
# - Transaction pooling mode (default)
# - Authentication via userlist file
# - Configurable pool sizes
#
# Configuration via systemSettings:
# - pgBouncerEnable: Enable PgBouncer
# - pgBouncerPort: Listening port (default: 6432)
# - pgBouncerPoolMode: Pool mode - session, transaction, or statement (default: transaction)
# - pgBouncerMaxClientConn: Maximum client connections (default: 1000)
# - pgBouncerDefaultPoolSize: Default pool size per user/database (default: 20)

{ pkgs, lib, systemSettings, config, ... }:

let
  cfg = {
    enable = systemSettings.pgBouncerEnable or false;
    port = systemSettings.pgBouncerPort or 6432;
    poolMode = systemSettings.pgBouncerPoolMode or "transaction";
    maxClientConn = systemSettings.pgBouncerMaxClientConn or 1000;
    defaultPoolSize = systemSettings.pgBouncerDefaultPoolSize or 20;
  };

  # PostgreSQL settings for reference
  pgPort = systemSettings.postgresqlServerPort or 5432;
  pgUsers = systemSettings.postgresqlServerUsers or [];
  pgDatabases = systemSettings.postgresqlServerDatabases or [];

  # Build databases config - proxy all configured databases to local PostgreSQL
  databasesConfig = lib.concatMapStrings (db: ''
    ${db} = host=127.0.0.1 port=${toString pgPort} dbname=${db}
  '') pgDatabases;

  # Build userlist file content from PostgreSQL users
  # Format: "username" "password" or "username" "md5hash"
  # We'll use auth_query method to delegate authentication to PostgreSQL
  userlistContent = lib.concatMapStrings (user: ''
    "${user.name}" ""
  '') pgUsers;

in
lib.mkIf cfg.enable {
  services.pgbouncer = {
    enable = true;

    # Connection pooling settings
    settings = {
      # Database configuration - proxy to local PostgreSQL (moved from top-level)
      databases = lib.listToAttrs (map (db: {
        name = db;
        value = "host=127.0.0.1 port=${toString pgPort} dbname=${db}";
      }) pgDatabases);

      pgbouncer = {
        # databaseListenAddresses when set (AINF-470), else all interfaces as before.
        listen_addr = let l = systemSettings.databaseListenAddresses or [ ]; in
          if l == [ ] then "0.0.0.0" else lib.concatStringsSep "," l;
        listen_port = cfg.port;

        # Pool mode: transaction is best for web apps
        pool_mode = cfg.poolMode;

        # Connection limits
        max_client_conn = cfg.maxClientConn;
        default_pool_size = cfg.defaultPoolSize;
        min_pool_size = 5;
        reserve_pool_size = 5;
        reserve_pool_timeout = 3;

        # Authentication - delegate to PostgreSQL via SECURITY DEFINER function
        # pgbouncer.get_auth() runs as superuser to read pg_shadow (direct access denied)
        auth_type = "scram-sha-256";
        auth_query = "SELECT usename, passwd FROM pgbouncer.get_auth($1)";
        auth_user = "pgbouncer";
        # AINF-495 (2026-10-23): pgbouncer's own login to postgres used `trust` from 127.0.0.1,
        # and every rootless container reaches 127.0.0.1:5432 as 127.0.0.1 (slirp4netns) →
        # passwordless access to all 12 DBs. Now scram: the password is generated on the host
        # (homelab.secretFiles generate), set on the role in postgres postStart, and handed to
        # pgbouncer through auth_file (written by ExecStartPre as root into RuntimeDirectory).
        auth_file = "/run/pgbouncer/userlist.txt";

        # Logging
        log_connections = 1;
        log_disconnections = 1;
        log_pooler_errors = 1;

        # Admin access (for pgbouncer console)
        admin_users = "postgres";
        stats_users = "postgres";

        # Timeouts
        server_connect_timeout = 15;
        server_login_retry = 15;
        query_timeout = 0;
        query_wait_timeout = 120;
        client_idle_timeout = 0;
        server_idle_timeout = 600;

        # Security
        ignore_startup_parameters = "extra_float_digits";
      };
    };
  };

  # 0440 root:postgres — postgresql's postStart (which sets the role password) runs as the
  # postgres user; 0400 root took the whole DB down for 2 minutes on 2026-10-23.
  homelab.secretFiles."db-pgbouncer-password" = {
    generate = 48;
    mode = "0440";
    user = "root";
    group = "postgres";
  };

  systemd.services.pgbouncer.serviceConfig.ExecStartPre = lib.mkBefore [
    ("+" + pkgs.writeShellScript "pgbouncer-userlist" ''
      set -eu
      pw=$(cat /etc/secrets/db-pgbouncer-password)
      ${pkgs.coreutils}/bin/install -m 0400 -o pgbouncer -g pgbouncer /dev/null /run/pgbouncer/userlist.txt
      printf '"pgbouncer" "%s"\n' "$pw" > /run/pgbouncer/userlist.txt
    '')
  ];

  # Create pgbouncer user in PostgreSQL for auth_query (the SECURITY DEFINER function
  # below is owned by postgres, so the role itself needs NO privilege on pg_shadow).
  services.postgresql.ensureUsers = lib.mkIf (systemSettings.postgresqlServerEnable or false) [
    {
      name = "pgbouncer";
      ensureDBOwnership = false;
    }
  ];

  # Create pgbouncer schema + SECURITY DEFINER auth function in every proxied database
  # (pg_shadow requires superuser; auth_query runs in the target database, not postgres)
  systemd.services.postgresql.postStart = lib.mkIf (systemSettings.postgresqlServerEnable or false) (lib.mkAfter ''
    PSQL="psql --port=${toString pgPort}"
    if [ -s /etc/secrets/db-pgbouncer-password ]; then
      pgbpw=$(cat /etc/secrets/db-pgbouncer-password)
      $PSQL -c "ALTER USER pgbouncer WITH PASSWORD '$pgbpw';" || true
    fi
    $PSQL -c "REVOKE SELECT ON pg_catalog.pg_shadow FROM pgbouncer;" || true
    for db in ${lib.concatStringsSep " " pgDatabases}; do
      $PSQL -d "$db" -c "CREATE SCHEMA IF NOT EXISTS pgbouncer AUTHORIZATION pgbouncer;" || true
      $PSQL -d "$db" -c "
        CREATE OR REPLACE FUNCTION pgbouncer.get_auth(p_usename TEXT)
        RETURNS TABLE(usename name, passwd text) AS
        \$\$
          SELECT usename, passwd::text FROM pg_catalog.pg_shadow WHERE usename = p_usename;
        \$\$
        LANGUAGE sql SECURITY DEFINER;
      " || true
      $PSQL -d "$db" -c "REVOKE ALL ON FUNCTION pgbouncer.get_auth(TEXT) FROM PUBLIC;" || true
      $PSQL -d "$db" -c "GRANT EXECUTE ON FUNCTION pgbouncer.get_auth(TEXT) TO pgbouncer;" || true
    done
  '');

  # Open firewall port (gated by databaseFirewallOpen — false on VPS where only local access needed)
  networking.firewall.allowedTCPPorts =
    lib.optionals (systemSettings.databaseFirewallOpen or true) [ cfg.port ];
}
