# MariaDB Server Module
#
# Configures a centralized MariaDB server for hosting databases.
# Designed for LXC_database container to serve Nextcloud and other apps.
#
# Features:
# - MariaDB server with secure defaults
# - Multiple database/user creation
# - Network authentication for LAN clients
# - Prometheus mysqld_exporter integration
#
# Configuration via systemSettings:
# - mariadbServerEnable: Enable the MariaDB server
# - mariadbServerPort: Server port (default: 3306)
# - mariadbServerDatabases: List of database names to create
# - mariadbServerUsers: List of { name, passwordFile, privileges } records

{ pkgs, lib, systemSettings, config, ... }:

let
  cfg = {
    enable = systemSettings.mariadbServerEnable or false;
    port = systemSettings.mariadbServerPort or 3306;
    databases = systemSettings.mariadbServerDatabases or [];
    users = systemSettings.mariadbServerUsers or [];
    bindAddress = systemSettings.databaseBindAddress or "0.0.0.0";
    # Comma list needs MariaDB >= 10.11 (VPS_PROD runs 11.4.13, 2026-11-13).
    listenAddresses = let l = systemSettings.databaseListenAddresses or [ ]; in
      if l == [ ] then [ (systemSettings.databaseBindAddress or "0.0.0.0") ] else l;
  };

  # Build ensureDatabases list
  ensureDatabases = cfg.databases;

  # Build ensureUsers list from user configs
  # Format: { name, ensurePermissions }
  ensureUsers = map (user: {
    name = user.name;
    ensurePermissions = user.privileges or {
      "${user.database or "*"}.*" = "ALL PRIVILEGES";
    };
  }) cfg.users;

  # Grant monitoring permissions to mysql user for the exporter (uses socket auth)
  # The exporter runs as OS user 'mysql' and connects via unix socket
  exporterUser = lib.optional (systemSettings.prometheusMariadbExporterEnable or false) {
    name = "mysql";
    ensurePermissions = {
      "*.*" = "PROCESS, REPLICATION CLIENT, SELECT";
    };
  };

in
lib.mkIf cfg.enable {
  services.mysql = {
    enable = true;
    package = pkgs.mariadb;

    # Create databases
    ensureDatabases = ensureDatabases;

    # Create users (including exporter user if monitoring enabled)
    ensureUsers = ensureUsers ++ exporterUser;

    # MariaDB configuration
    settings = {
      mysqld = {
        # Network settings - bind address from systemSettings
        bind-address = lib.concatStringsSep "," cfg.listenAddresses;
        port = cfg.port;

        # Performance tuning
        innodb_buffer_pool_size = "1G";
        innodb_log_file_size = "256M";
        innodb_flush_log_at_trx_commit = 2;
        innodb_flush_method = "O_DIRECT";

        # Connection settings
        max_connections = 200;
        wait_timeout = 600;
        interactive_timeout = 600;

        # Query cache (disabled in MariaDB 10.1.7+, but explicit is good)
        query_cache_type = 0;
        query_cache_size = 0;

        # Character set
        character-set-server = "utf8mb4";
        collation-server = "utf8mb4_unicode_ci";

        # Logging
        slow_query_log = true;
        slow_query_log_file = "/var/log/mysql/slow.log";
        long_query_time = 2;

        # Security
        skip-name-resolve = true;
      };

      # Client defaults
      client = {
        default-character-set = "utf8mb4";
      };
    };
  };

  # Create log directory
  systemd.tmpfiles.rules = [
    "d /var/log/mysql 0750 mysql mysql -"
  ];

  # Set user passwords via postStart
  # MariaDB ensureUsers doesn't set passwords, so we handle it here
  systemd.services.mysql.postStart = let
    # AINF-499 (2026-10-23): one account per host in mariadbServerUserHosts (default [ "%" ] = old
    # behaviour). The VPS lists 127.0.0.1 (rootless containers arrive there via slirp4netns) plus the
    # workstations that keep DB access; every other host row of the user is dropped (the legacy
    # nextcloud@'192.168.8.%' from the NAS era went that way). 'localhost' (socket) is kept as is.
    # GOTCHA (AINF-465, 2026-11-05): dropping a host row orphans every trigger/view/routine whose DEFINER is that
    # account → error 1449 on each use. Nextcloud Memories' memories_fcu_trg (AFTER UPDATE ON oc_filecache) had
    # DEFINER nextcloud@'%': every filecache update failed for 13 days (webdav errors, mount scans of Aga's folders).
    # Before changing mariadbServerUserHosts: SELECT DEFINER FROM information_schema.{TRIGGERS,VIEWS,ROUTINES,EVENTS}.
    hosts = systemSettings.mariadbServerUserHosts or [ "%" ];
    hostList = lib.concatMapStringsSep "," (h: "'${h}'") (hosts ++ [ "localhost" ]);
    setPasswordSQL = lib.concatMapStrings (user:
      if user ? passwordFile && user.passwordFile != "" then ''
        password=$(cat "${user.passwordFile}")
      '' + lib.concatMapStrings (h: ''
        ${pkgs.mariadb}/bin/mysql -e "CREATE USER IF NOT EXISTS '${user.name}'@'${h}' IDENTIFIED BY '$password';"
        ${pkgs.mariadb}/bin/mysql -e "ALTER USER '${user.name}'@'${h}' IDENTIFIED BY '$password';"
        ${pkgs.mariadb}/bin/mysql -e "GRANT ALL PRIVILEGES ON ${user.database or "*"}.* TO '${user.name}'@'${h}';"
      '') hosts + ''
        ${pkgs.mariadb}/bin/mysql -e "ALTER USER IF EXISTS '${user.name}'@'localhost' IDENTIFIED BY '$password';"
        for h in $(${pkgs.mariadb}/bin/mysql -N -e "SELECT host FROM mysql.user WHERE user='${user.name}' AND host NOT IN (${hostList});"); do
          ${pkgs.mariadb}/bin/mysql -e "DROP USER IF EXISTS '${user.name}'@'$h';"
        done
        ${pkgs.mariadb}/bin/mysql -e "FLUSH PRIVILEGES;"
      '' else ""
    ) cfg.users;
  in lib.mkAfter ''
    ${setPasswordSQL}
    # AINF-499 (2026-10-23): drop the stock password-less anonymous accounts (empty user at localhost and at the hostname).
    ${pkgs.mariadb}/bin/mysql -e "DROP USER IF EXISTS '''@'localhost';"
    ${pkgs.mariadb}/bin/mysql -e "DROP USER IF EXISTS '''@'$(${pkgs.nettools}/bin/hostname)';"
    ${pkgs.mariadb}/bin/mysql -e "FLUSH PRIVILEGES;"
  '';

  # Prometheus mysqld_exporter config file for socket authentication
  # Uses mysql OS user via unix socket (OS user must match MySQL user)
  environment.etc."prometheus-mysqld-exporter.cnf" = lib.mkIf (systemSettings.prometheusMariadbExporterEnable or false) {
    text = ''
      [client]
      user = mysql
      socket = /run/mysqld/mysqld.sock
    '';
    mode = "0440";
    user = "mysql";
    group = "mysql";
  };

  # Prometheus mysqld_exporter for monitoring
  services.prometheus.exporters.mysqld = lib.mkIf (systemSettings.prometheusMariadbExporterEnable or false) {
    enable = true;
    port = systemSettings.prometheusMariadbExporterPort or 9104;
    listenAddress = "127.0.0.1";
    # Run as mysql user for socket authentication
    runAsLocalSuperUser = true;
    # Config file with socket connection settings
    configFile = "/etc/prometheus-mysqld-exporter.cnf";
    # Enable per-database metrics collectors
    extraFlags = [
      "--collect.info_schema.tables"
      "--collect.info_schema.innodb_tablespaces"
      "--collect.info_schema.processlist"
    ];
  };

  # Open firewall ports (gated by databaseFirewallOpen — false on VPS where only local access needed)
  networking.firewall.allowedTCPPorts =
    lib.optionals (systemSettings.databaseFirewallOpen or true) [
      cfg.port
    ] ++ lib.optionals ((systemSettings.databaseFirewallOpen or true) && (systemSettings.prometheusMariadbExporterEnable or false))
      [ (systemSettings.prometheusMariadbExporterPort or 9104) ];
}
