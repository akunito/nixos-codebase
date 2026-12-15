# Grafana & Prometheus Monitoring Stack
#
# This module configures a centralized monitoring server with:
# - Grafana (web UI) on port 3002
# - Prometheus (metrics database) on port 9090
# - Local Node Exporter on port 9091 (for monitoring the monitoring server itself)
#
# Remote targets are configured via systemSettings.prometheusRemoteTargets:
# [
#   { name = "lxc_home"; host = "192.168.8.80"; nodePort = 9100; cadvisorPort = 9092; }
#   ...
# ]
#
# Accessed via nginx reverse proxy:
# - Grafana (local): https://grafana.local.akunito.com (port 443, SSL)
# - Grafana (public): https://grafana.akunito.com (via Cloudflare Tunnel, port 80 → nginx)
# - Prometheus: https://prometheus.local.akunito.com (port 443, SSL, with basic auth + IP whitelist)

{ pkgs, lib, systemSettings, userSettings, config, ... }:

let
  # Domain secrets are passed through systemSettings by each profile
  wildcardLocal = systemSettings.wildcardLocal or "local.example.com";
  publicDomain = systemSettings.publicDomain or "example.com";
  grafanaAlertsFrom = systemSettings.grafanaAlertsFrom or systemSettings.notificationFromEmail or "alerts@example.com";
  alertEmail = systemSettings.notificationToEmail or "admin@example.com";
  remoteTargets = systemSettings.prometheusRemoteTargets or [];
  appTargets = systemSettings.prometheusAppTargets or [];
  localSslEnable = systemSettings.grafanaLocalSslEnable or true;

  # Pocket ID OIDC login (auth.akunito.com). Enabled when a client id is provided.
  oauthClientId = systemSettings.grafanaOauthClientId or "";
  oauthEnabled = oauthClientId != "";
  oauthAdminGroup = systemSettings.grafanaOauthAdminGroup or "";
  # AINF-603: role_attribute_path is a JMESPath over the id_token/userinfo claims, and grafana.ini is
  # parsed by go-ini v1.67.1, which strips ONE pair of quotes surrounding a whole value: the old
  # `'Admin'` reached JMESPath as the field lookup `Admin` → null → auto_assign_org_role (Viewer).
  # Measured with Grafana 13.0.13's libs (go-ini v1.67.1, jmespath-community v1.1.1), 2026-12-01.
  # So the expression must not start AND end with the same quote. `|| []` keeps a login without a
  # groups claim on Viewer instead of a JMESPath type error. Empty group: no path → auto_assign_org_role.
  oauthRolePath =
    lib.throwIfNot (builtins.match "[A-Za-z0-9._-]+" oauthAdminGroup != null)
      "grafanaOauthAdminGroup must match [A-Za-z0-9._-]+ (it is spliced into a JMESPath literal)"
      "contains(groups[*] || `[]`, '${oauthAdminGroup}') && 'Admin' || 'Viewer'";

  # Build scrape configs for remote Node Exporters / cAdvisors
  # node = which machine a series belongs to (alert routing groups and mutes on
  # it); role = always_on|roaming decides whether HostDown applies.
  # scrapeInterval/scrapeTimeout are optional per target (AINF-463): an offline
  # workstation costs a full scrape_timeout per attempt, and tailscaled logs every
  # SYN to an offline peer (open-conn-track + magicsock "derp does not know about
  # peer"), so 15s/10s = 240 attempts x 4 SYNs (0/1/3/7 s) per hour per target.
  # onlineGate = true (only with prometheusOnlineGateEnable): the target comes from
  # a file_sd file that prometheus-online-sd empties while `tailscale status`
  # says the peer is offline, so it is never dialed. Its `up` series is then
  # absent rather than 0 — do not gate a node whose up history a rule averages
  # (x13/desk: NasWorkstationBackupStale).
  onlineGateEnable = systemSettings.prometheusOnlineGateEnable or false;
  onlineSdDir = "/var/lib/prometheus-online-sd";
  isGated = target: onlineGateEnable && (target.onlineGate or false);
  nodeGroups = target: port: [{
    targets = [ "${target.host}:${toString port}" ];
    labels = {
      # AINF-706: nix-farm's ring filter needs instance = the bare target name and job = <instance>_node (here and
      # monitoring/monitoring_node below); dropping this label (→ host:9100) silently stops every rollout ring counting
      instance = target.name;
      container = target.name;
      node = target.name;
      role = target.role or "roaming";
    };
  }];
  remoteScrapeConfig = target: suffix: port: {
    job_name = "${target.name}_${suffix}";
  } // (if isGated target
    then { file_sd_configs = [{ files = [ "${onlineSdDir}/${target.name}_${suffix}.json" ]; }]; }
    else { static_configs = nodeGroups target port; })
    // lib.optionalAttrs (target ? scrapeInterval) { scrape_interval = target.scrapeInterval; }
    // lib.optionalAttrs (target ? scrapeTimeout) { scrape_timeout = target.scrapeTimeout; };

  remoteNodeScrapeConfigs = map (target: remoteScrapeConfig target "node" target.nodePort) remoteTargets;

  # filter out targets with null cadvisorPort
  remoteCadvisorScrapeConfigs = map (target: remoteScrapeConfig target "docker" target.cadvisorPort)
    (builtins.filter (t: t.cadvisorPort != null) remoteTargets);

  # One line per gated job: tailscale host, sd file, full target group.
  gatedTargets = builtins.filter isGated remoteTargets;
  onlineSdEntries = lib.concatMapStrings (t:
    lib.concatMapStrings ({ suffix, port }: lib.optionalString (port != null) ''
      w ${lib.escapeShellArg t.host} ${t.name}_${suffix}.json ${pkgs.writeText "sd-${t.name}_${suffix}.json" (builtins.toJSON (nodeGroups t port))}
    '') [ { suffix = "node"; port = t.nodePort; } { suffix = "docker"; port = t.cadvisorPort; } ]
  ) gatedTargets;

  # Local scrape configs (for the monitoring server itself)
  localScrapeConfigs = [
    {
      job_name = "monitoring_node";
      static_configs = [{
        targets = [ "127.0.0.1:${toString config.services.prometheus.exporters.node.port}" ];
        labels = {
          instance = "monitoring";
          container = "monitoring";
          node = "vps";
          role = "always_on";
        };
      }];
    }
  ] ++ lib.optionals (systemSettings.wireguardServerMetricsEnable or false) [
    {
      job_name = "wireguard";
      static_configs = [{
        targets = [ "127.0.0.1:${toString config.services.prometheus.exporters.wireguard.port}" ];
        labels = { instance = "monitoring"; node = "vps"; role = "always_on"; };
      }];
    }
  ] ++ lib.optionals (systemSettings.prometheusExporterCadvisorEnable or false) [
    {
      job_name = "vps_docker";
      static_configs = [{
        targets = [ "127.0.0.1:${toString (systemSettings.prometheusCadvisorPort or 9092)}" ];
        labels = {
          instance = "vps";
          node = "vps";
          role = "always_on";
        };
      }];
    }
  ];

  # Build scrape configs for application exporters.
  # scrapeInterval/scrapeTimeout are optional per target: exporters that query
  # their app synchronously (nvidia-smi per scrape) can overrun the global 15 s
  # interval and its implicit 10 s timeout. Every overrun is a failed scrape and
  # enough of them in a row is a false AppExporterTargetDown, so those jobs get a
  # slower interval and a timeout with real headroom.
  appScrapeConfigs = map (target: {
    job_name = "${target.name}_app";
    static_configs = [{
      targets = [ "${target.host}:${toString target.port}" ];
      labels = {
        instance = target.name;
        app = target.name;
        # exporters that live on another machine say so (node = "nas")
        node = target.node or "vps";
      };
    }];
  } // lib.optionalAttrs (target ? scrapeInterval) { scrape_interval = target.scrapeInterval; }
    // lib.optionalAttrs (target ? scrapeTimeout) { scrape_timeout = target.scrapeTimeout; }
  ) appTargets;

in
{
  services.grafana = {
    enable = true;
    settings = {
      server = {
        http_addr = "127.0.0.1";
        http_port = 3002;
        protocol = "http";
        domain = "grafana.${wildcardLocal}";
        # Allow both local and public domains (local via nginx SSL, public via Cloudflare Tunnel)
        enforce_domain = false;
        # Canonical external URL — needed so the OAuth redirect_uri is correct.
        # Use the public domain (reachable over Tailscale hairpin + internet).
        root_url = lib.mkIf oauthEnabled "https://grafana.${publicDomain}";
      };

      # SMTP configuration for alerts (uses local postfix relay)
      smtp = {
        enabled = true;
        host = systemSettings.smtpRelayHost or "192.168.8.89:25";
        from_address = grafanaAlertsFrom;
        from_name = "Grafana Monitoring";
        skip_verify = true;  # Local relay, no TLS
      };

      # Unified alerting (Grafana 9+) - replaces legacy alerting
      unified_alerting = {
        enabled = true;
      };

      # Allow unsigned community plugins (SQLite datasource for finance data)
      plugins = {
        allow_loading_unsigned_plugins = "frser-sqlite-datasource";
      };

      # Enable public dashboards feature (Grafana 9.1+)
      # Allows creating shareable, read-only versions of specific dashboards
      # without exposing the full Grafana instance
      feature_toggles = {
        publicDashboards = true;
      };

      # Security settings for embedding dashboards in external sites (e.g., portfolio, control panel)
      security = {
        # 26.05: secret_key has no default any more (hard eval assertion). Read at runtime from the secret file below, same $__file{} pattern as the OIDC client secret.
        secret_key = "$__file{/etc/secrets/grafana-secret-key}";
        allow_embedding = true;
        # Allow cookies to work in iframes (required for authentication in embedded dashboards)
        cookie_samesite = "none";
        cookie_secure = true;
      };

      # AINF-484 (2026-10-23): anonymous OFF: an anonymous Viewer could run raw SQL against the Finance SQLite
      # datasource. grafana.akunito.com (tunnel) has had Cloudflare Access in front since then (302 to
      # cloudflareaccess.com, 2026-12-07); grafana.local (Tailscale nginx) has no forward-auth.
      # The portfolio embed uses a Grafana PUBLIC DASHBOARD (/public-dashboards/<token>),
      # which does not need anonymous auth — measured 2026-10-23.
      "auth.anonymous" = {
        enabled = false;
        org_name = "Main Org.";
        org_role = "Viewer";
      };

      # Pocket ID OIDC login (auth.akunito.com). Built-in admin login stays as fallback.
      # Client secret read from /etc/secrets at runtime (not baked into grafana.ini).
      "auth.generic_oauth" = lib.mkIf oauthEnabled ({
        enabled = true;
        name = "Pocket ID";
        icon = "signin";
        client_id = oauthClientId;
        client_secret = "$__file{/etc/secrets/grafana-oauth-client-secret}";
        scopes = "openid email profile groups"; # groups claim = Pocket ID group names (v2.19.1 claims_service.go)
        auth_url = "https://auth.${publicDomain}/authorize";
        token_url = "https://auth.${publicDomain}/api/oidc/token";
        api_url = "https://auth.${publicDomain}/api/oidc/userinfo";
        use_pkce = true;
        login_attribute_path = "preferred_username";
        email_attribute_path = "email";
        name_attribute_path = "name";
        # AINF-644 (2026-12-07): no sign-up. With true, every Pocket ID account (Aga's included) became a Viewer on first
        # login, and in Grafana OSS every Viewer can POST raw SQL to the Finance SQLite datasource via /api/ds/query.
        # Existing users log in through their user_auth row (auth_id = Pocket ID sub: recreating the Pocket ID account
        # locks it out). No email/login fallback (oauth_allow_insecure_email_lookup off), so a user an admin creates by
        # hand is NOT matched either: a new account needs a one-off deploy with true (Grafana 13.0.13 user_sync.go).
        allow_sign_up = false;
      } // lib.optionalAttrs (oauthAdminGroup != "") {
        # Members of grafanaOauthAdminGroup → org Admin, re-synced on every login (the Viewer branch only matters if
        # allowed_groups below is ever dropped).
        role_attribute_path = oauthRolePath;
        # Only grafanaOauthAdminGroup may log in at all: Grafana 13.0.13 validateUserAccess → isGroupMember rejects
        # before the user is looked up or created. Without groups_attribute_path the group list is empty and every
        # OAuth login is rejected.
        groups_attribute_path = "groups";
        allowed_groups = oauthAdminGroup;
      });
    };

    # Dashboard and data source provisioning
    provision = {
      enable = true;

      # Data source provisioning (fixed UID for dashboard references)
      datasources.settings.datasources = [
        {
          name = "Prometheus";
          type = "prometheus";
          url = "http://127.0.0.1:${toString config.services.prometheus.port}";
          isDefault = true;
          editable = false;
          uid = "prometheus";
        }
        {
          name = "Finance SQLite";
          type = "frser-sqlite-datasource";
          jsonData = {
            # URI format with immutable=1 for read-only access to WAL-mode DB
            path = "file:/home/${userSettings.username}/.openclaw/finance-data/vaultkeeper.db?immutable=1";
          };
          editable = false;
          uid = "finance-sqlite";
        }
      ];

      # Dashboard provisioning from /etc/grafana-dashboards
      dashboards.settings.providers = [{
        name = "Infrastructure";
        type = "file";
        disableDeletion = false;
        allowUiUpdates = true;  # Allow editing provisioned dashboards in UI (export to repo to persist)
        options = {
          path = "/etc/grafana-dashboards";
          foldersFromFilesStructure = true;
        };
      }];

      # Contact points only apply to GRAFANA-MANAGED rules, of which there are
      # none — every rule here is a Prometheus rule delivered by Alertmanager
      # (system/app/alertmanager.nix, which also owns the Telegram routing).
      # The email contact point stays for anything created in the UI.
      alerting.contactPoints.settings = {
        apiVersion = 1;
        contactPoints = [
          {
            orgId = 1;
            name = "email-alerts";
            receivers = [{
              uid = "email-receiver";
              type = "email";
              settings = {
                addresses = alertEmail;
                singleEmail = true;
              };
            }];
          }
        ];
      };

      alerting.policies.settings = {
        apiVersion = 1;
        policies = [{
          orgId = 1;
          receiver = "email-alerts";
          group_by = ["alertname" "severity"];
          group_wait = "30s";
          group_interval = "5m";
          repeat_interval = "4h";
        }];
      };
    };
  };

  services.prometheus = {
    enable = true;
    port = 9090;
    listenAddress = "127.0.0.1";
    webExternalUrl = "https://prometheus.${wildcardLocal}";
    globalConfig.scrape_interval = "15s";

    # AINF-494 (2026-10-23): no admin API / lifecycle — every rootless container reaches
    # 127.0.0.1:9090 (slirp4netns host loopback) and could delete series or /-/quit.
    # To purge stale series: re-add --web.enable-admin-api temporarily, or promtool tsdb.
    extraFlags = [
      "--storage.tsdb.retention.time=90d"
      "--query.timeout=10s"
      "--query.max-samples=5000000"
      "--query.max-concurrency=4"
    ] ++ lib.optional (systemSettings.prometheusRetentionSize != null)
      "--storage.tsdb.retention.size=${systemSettings.prometheusRetentionSize}";

    # Local Node Exporter for monitoring server system metrics
    exporters = {
      node = {
        enable = true;
        listenAddress = "127.0.0.1";
        enabledCollectors = [
          "systemd"
          "processes"
          "tcpstat"   # node-exporter-full "TCP Stat" (host netns only: rootless-docker sockets are invisible)
          "textfile"  # Custom metrics from textfiles (auto-update status, backup status)
        ];
        extraFlags = [
          "--collector.textfile.directory=/var/lib/prometheus-node-exporter/textfile"
        ];
        port = 9091; # Different port from remote exporters to avoid confusion
      };
    };

    # Combine local + remote + app scrape configs
    scrapeConfigs = localScrapeConfigs ++ remoteNodeScrapeConfigs ++ remoteCadvisorScrapeConfigs ++ appScrapeConfigs;

    # Alert rules for infrastructure monitoring
    ruleFiles = [
      (pkgs.writeText "container-alerts.yml" (builtins.toJSON {
        groups = [
          {
            name = "container_alerts";
            rules = [
              # Container memory usage approaching limit
              {
                alert = "ContainerMemoryHigh";
                expr = ''(container_memory_working_set_bytes{name!=""} / (container_spec_memory_limit_bytes{name!=""} > 0)) * 100 > 85'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "Container {{ $labels.name }} memory usage high";
                  description = "Container {{ $labels.name }} on {{ $labels.instance }} is using {{ $value | printf \"%.1f\" }}% of its memory limit";
                };
              }
              # Container memory critical (>95%)
              {
                alert = "ContainerMemoryCritical";
                expr = ''(container_memory_working_set_bytes{name!=""} / (container_spec_memory_limit_bytes{name!=""} > 0)) * 100 > 95'';
                "for" = "2m";
                labels.severity = "critical";
                annotations = {
                  summary = "Container {{ $labels.name }} memory critical";
                  description = "Container {{ $labels.name }} on {{ $labels.instance }} is using {{ $value | printf \"%.1f\" }}% of its memory limit - OOM risk";
                };
              }
              # Container CPU throttling
              {
                alert = "ContainerCPUThrottling";
                expr = ''rate(container_cpu_cfs_throttled_seconds_total{name!=""}[5m]) > 0.5'';
                "for" = "10m";
                labels.severity = "warning";
                annotations = {
                  summary = "Container {{ $labels.name }} CPU throttled";
                  description = "Container {{ $labels.name }} on {{ $labels.instance }} is being CPU throttled";
                };
              }
              # Container restarting frequently
              {
                alert = "ContainerRestarting";
                expr = ''increase(container_restart_count{name!=""}[1h]) > 3'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "Container {{ $labels.name }} restarting";
                  description = "Container {{ $labels.name }} on {{ $labels.instance }} has restarted {{ $value | printf \"%.0f\" }} times in the last hour";
                };
              }
              # AINF-533: security news pipeline health (results reported by DESK/X13/VPS-fallback)
              {
                alert = "SecnewsNotRunning";
                # Any reported result counts: a degraded run (triage-failed: no-AI rule, still scanned and
                # notified) is SecnewsRunFailed's job; with last_ok this fired as "no run" on 2026-11-16 while
                # DESK and X13 had both run (old-org token), AINF-556.
                expr = ''time() - secnews_last_run_timestamp > 50 * 3600'';
                "for" = "30m";
                labels.severity = "warning";
                annotations = {
                  summary = "Security news pipeline: no run at all for {{ $value | humanizeDuration }}";
                  description = "No DESK/X13 run (or VPS fallback) reported any result in > 50 h (degraded runs fire SecnewsRunFailed instead). Check: systemctl --user status secnews (DESK/X13), journalctl --user -u secnews, systemctl status secnews-fallback (VPS)";
                };
              }
              {
                alert = "SecnewsRunFailed";
                expr = ''secnews_last_status_ok == 0'';
                "for" = "10m";
                labels.severity = "warning";
                annotations = {
                  summary = "Security news pipeline: last run reported {{ $labels.status }}";
                  description = "triage-failed usually means the Claude token was rejected/expired or limits hit (alerts fell back to the no-AI rule); notify-failed = Telegram relay; plan-failed = Opus/Plane stage; crashed = see journalctl --user -u secnews";
                };
              }
              {
                alert = "SecnewsTokenExpiring";
                expr = ''secnews_token_expiry_timestamp - time() < 30 * 86400'';
                "for" = "1h";
                labels.severity = "warning";
                annotations = {
                  summary = "Claude pipeline token on {{ $labels.host }} expires in {{ $value | humanizeDuration }}";
                  description = "Run `claude setup-token` on DESK, store it with the read -rs one-liner (docs/akunito/plans/security-news-pipeline.md) and copy it to X13.";
                };
              }
              {
                alert = "SecnewsTokenExpiringSoon";
                expr = ''secnews_token_expiry_timestamp - time() < 7 * 86400'';
                "for" = "1h";
                labels.severity = "critical";
                annotations = {
                  summary = "Claude pipeline token on {{ $labels.host }} expires in {{ $value | humanizeDuration }}";
                  description = "After expiry the triage stops (alerts fall back to the no-AI rule). Renew with `claude setup-token`.";
                };
              }
              # AINF-535: failed/crashed containers (cAdvisor loses stopped ones, so ContainerDown can't see them)
              {
                alert = "ContainerFailed";
                expr = ''host_container_failed == 1'';
                "for" = "5m";
                labels.severity = "critical";
                annotations = {
                  summary = "Container {{ $labels.name }} failed on {{ $labels.instance }}";
                  description = "{{ $labels.mode }} container {{ $labels.name }} exited with an error or could not start (docker inspect: start error or non-clean exit under a restart policy) for more than 5 minutes";
                };
              }
              {
                alert = "ContainerUnhealthy";
                expr = ''host_container_unhealthy == 1'';
                "for" = "10m";
                labels.severity = "warning";
                annotations = {
                  summary = "Container {{ $labels.name }} unhealthy on {{ $labels.instance }}";
                  description = "{{ $labels.mode }} container {{ $labels.name }} is running but its healthcheck has reported unhealthy for more than 10 minutes";
                };
              }
              # Container down (not running)
              {
                alert = "ContainerDown";
                expr = ''absent(container_memory_usage_bytes{name=~".+"}) or (container_last_seen{name!=""} < (time() - 60))'';
                # > Prometheus' 5-minute staleness window: after a restart/label change the
                # old series linger that long and would otherwise fire a false critical
                "for" = "6m";
                labels.severity = "critical";
                annotations = {
                  summary = "Container {{ $labels.name }} is down";
                  description = "Container {{ $labels.name }} on {{ $labels.instance }} has been down for more than 2 minutes";
                };
              }
            ];
          }
          {
            name = "node_alerts";
            rules = [
              # High memory usage on host
              {
                alert = "HostMemoryHigh";
                expr = ''(1 - (node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)) * 100 > 90'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "Host {{ $labels.instance }} memory high";
                  description = "Host {{ $labels.instance }} memory usage is {{ $value | printf \"%.1f\" }}%";
                };
              }
              # High CPU usage on host
              {
                alert = "HostCPUHigh";
                expr = ''100 - (avg by(instance) (irate(node_cpu_seconds_total{mode="idle"}[5m])) * 100) > 85'';
                "for" = "10m";
                labels.severity = "warning";
                annotations = {
                  summary = "Host {{ $labels.instance }} CPU high";
                  description = "Host {{ $labels.instance }} CPU usage is {{ $value | printf \"%.1f\" }}%";
                };
              }
              # Disk space low
              {
                alert = "HostDiskSpaceLow";
                expr = ''(node_filesystem_avail_bytes{fstype!~"tmpfs|overlay"} / node_filesystem_size_bytes{fstype!~"tmpfs|overlay"}) * 100 < 15'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "Host {{ $labels.instance }} disk space low";
                  description = "Host {{ $labels.instance }} filesystem {{ $labels.mountpoint }} has only {{ $value | printf \"%.1f\" }}% free";
                };
              }
              # Disk space critical
              {
                alert = "HostDiskSpaceCritical";
                expr = ''(node_filesystem_avail_bytes{fstype!~"tmpfs|overlay"} / node_filesystem_size_bytes{fstype!~"tmpfs|overlay"}) * 100 < 5'';
                "for" = "2m";
                labels.severity = "critical";
                annotations = {
                  summary = "Host {{ $labels.instance }} disk space critical";
                  description = "Host {{ $labels.instance }} filesystem {{ $labels.mountpoint }} has only {{ $value | printf \"%.1f\" }}% free";
                };
              }
              # Host down — only for nodes that are supposed to be up 24/7.
              # Laptops/desktops (role=roaming) are off most of the day; the NAS is
              # always_on but muted 23:00-16:05 by Alertmanager while it sleeps.
              {
                alert = "HostDown";
                expr = ''up{job=~".*_node", role="always_on"} == 0'';
                "for" = "2m";
                labels.severity = "critical";
                annotations = {
                  summary = "Host {{ $labels.instance }} is down";
                  description = "Node exporter on {{ $labels.instance }} has been unreachable for more than 2 minutes";
                };
              }
              # Host memory critically low (<1GB available)
              {
                alert = "HostMemoryCritical";
                expr = ''node_memory_MemAvailable_bytes < 1073741824'';
                "for" = "5m";
                labels.severity = "critical";
                annotations = {
                  summary = "Host {{ $labels.instance }} memory critically low";
                  description = "Host {{ $labels.instance }} has less than 1GB available memory";
                };
              }
              # Memory PSI: tasks fully stalled on memory >5 % of the time for 10 min (swap thrash / reclaim storm; DESK zram AINF-443)
              {
                alert = "HostMemoryPressure";
                expr = ''rate(node_pressure_memory_stalled_seconds_total[5m]) > 0.05'';
                "for" = "10m";
                labels.severity = "warning";
                annotations = {
                  summary = "Host {{ $labels.instance }} under memory pressure";
                  description = "Host {{ $labels.instance }} has all tasks stalled on memory {{ $value | humanizePercentage }} of the time (PSI full) for 10 minutes";
                };
              }
              # NVMe Composite within 7 °C of the drive's own WCTEMP (hwmon temp1_max): Samsung 980 82 → 75, Lexar NQ790 90 → 83.
              # AINF-449 measured 2026-10-22: the 980 (fw 2B4QFXO7) reports isolated single-read 83.85 °C Composite spikes (33.85 → 83.85 → 33.85 within 2 s, never 2 min in a row in 30 d) — `for` must stay ≥ a few scrapes or every spike pages. Sensor 2 (temp3) has no threshold (max 65261) and read 100.85 °C while models were loaded from root (Oct 14–20).
              {
                alert = "HostNvmeTemperature";
                expr = ''node_hwmon_temp_celsius{chip=~"nvme.*",sensor="temp1"} > on(instance, job, chip, sensor) (node_hwmon_temp_max_celsius{chip=~"nvme.*",sensor="temp1"} - 7)'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "Host {{ $labels.instance }} NVMe {{ $labels.chip }} hot";
                  description = "Host {{ $labels.instance }} NVMe {{ $labels.chip }} Composite is {{ $value | printf \"%.1f\" }}C for 5 minutes, within 7C of the drive's warning threshold (throttling next)";
                };
              }
              # Secondary NVMe sensors (controller/NAND) have no threshold of their own; the 980's Sensor 2 hit 100.85 °C while Composite stayed under 71 (same episode).
              {
                alert = "HostNvmeSensorHot";
                expr = ''node_hwmon_temp_celsius{chip=~"nvme.*",sensor!="temp1"} > 90'';
                "for" = "10m";
                labels.severity = "warning";
                annotations = {
                  summary = "Host {{ $labels.instance }} NVMe {{ $labels.chip }} {{ $labels.sensor }} above 90C";
                  description = "Host {{ $labels.instance }} NVMe {{ $labels.chip }} sensor {{ $labels.sensor }} is {{ $value | printf \"%.1f\" }}C for 10 minutes (controller/NAND sensor, no firmware threshold)";
                };
              }
              # TLS certificate expiring soon (<7 days)
              {
                alert = "TLSCertExpiringSoon";
                expr = ''probe_ssl_earliest_cert_expiry - time() < 7 * 86400'';
                "for" = "1h";
                labels.severity = "warning";
                annotations = {
                  summary = "TLS certificate expiring soon for {{ $labels.instance }}";
                  description = "Certificate for {{ $labels.instance }} expires in {{ $value | humanizeDuration }}";
                };
              }
              # TLS certificate expiring critical (<3 days)
              {
                alert = "TLSCertExpiryCritical";
                expr = ''probe_ssl_earliest_cert_expiry - time() < 3 * 86400'';
                "for" = "30m";
                labels.severity = "critical";
                annotations = {
                  summary = "TLS certificate expiring in under 3 days for {{ $labels.instance }}";
                  description = "Certificate for {{ $labels.instance }} expires in {{ $value | humanizeDuration }} - immediate renewal needed";
                };
              }
            ];
          }
          {
            # NAS power state for dashboards (public portfolio dashboard included): 1 online, 2 asleep
            # (scheduled), 0 DOWN. "Asleep" is the NAS's own word, not a clock: nas-suspend writes
            # nas_sleep_intent=1 + nas_scheduled_wake_timestamp and waits for a scrape before suspending;
            # the resume hook writes 0. Wake + 10 min grace covers exporter start-up. A crash, or a
            # failed RTC wake past the grace, is DOWN. max_over_time(up[1m]) = one failed scrape is not red.
            name = "nas_power";
            rules = [
              {
                record = "nas:power_state";
                labels.node = "nas";
                expr = ''
                  (max(max_over_time(up{job="nas_node"}[1m])) == 1)
                  or on() (
                    2 * (max(last_over_time(nas_sleep_intent[20h])) == 1)
                    and on() (max(last_over_time(nas_scheduled_wake_timestamp[20h])) + 600 > time())
                  )
                  or on() (max(up{job="nas_node"}) * 0)
                '';
              }
            ];
          }
          {
            name = "wireguard_alerts";
            # 2026-10-29: the old rules read wireguard_interface_up / _pfsense_connected / _active_peers,
            # which nothing ever exported — they could not fire. Now: node_network_info (wg0 operstate is
            # always "unknown", so node_network_up is useless) + prometheus-wireguard-exporter.
            rules = [
              {
                alert = "WireGuardInterfaceDown";
                expr = ''absent(node_network_info{job="monitoring_node",device="wg0",adminstate="up"})'';
                "for" = "2m";
                labels = { severity = "critical"; node = "vps"; };
                annotations = {
                  summary = "WireGuard interface wg0 is down on the VPS";
                  description = "wg0 is missing or administratively down: the VPS <-> pfSense recovery tunnel is gone.";
                };
              }
              {
                # Handshakes renew every ~2 min while traffic or keepalive (25 s) flows; 5 min = tunnel dead.
                alert = "WireGuardPfSenseDisconnected";
                expr = ''wireguard_latest_handshake_delay_seconds{friendly_name="pfsense"} > 300'';
                "for" = "2m";
                labels = { severity = "critical"; node = "vps"; };
                annotations = {
                  summary = "WireGuard tunnel to pfSense is down";
                  description = "Last handshake with pfSense was {{ $value | humanizeDuration }} ago (recovery path to home is unavailable).";
                };
              }
              {
                alert = "WireGuardExporterDown";
                expr = ''up{job="wireguard"} == 0'';
                "for" = "5m";
                labels = { severity = "warning"; node = "vps"; };
                annotations = {
                  summary = "prometheus-wireguard-exporter is down on the VPS";
                  description = "WireGuard tunnel alerts are blind until the exporter is back.";
                };
              }
            ];
          }
          {
            name = "backup_alerts";
            rules = [
              # Backup too old (more than 25 hours - allows for daily backup window)
              {
                alert = "BackupTooOld";
                expr = ''backup_age_seconds{repo=~"home_nfs|home_legacy"} > 90000'';
                "for" = "1h";
                labels.severity = "warning";
                annotations = {
                  summary = "Backup is too old on {{ $labels.instance }}";
                  description = "Last backup on {{ $labels.instance }} was {{ $value | humanizeDuration }} ago";
                };
              }
              # Backup critically old (more than 48 hours)
              {
                alert = "BackupCriticallyOld";
                expr = ''backup_age_seconds{repo=~"home_nfs|home_legacy"} > 172800'';
                "for" = "1h";
                labels.severity = "critical";
                annotations = {
                  summary = "Backup is critically old on {{ $labels.instance }}";
                  description = "Last backup on {{ $labels.instance }} was {{ $value | humanizeDuration }} ago - immediate attention required";
                };
              }
              # Backup repository unhealthy
              {
                alert = "BackupRepositoryUnhealthy";
                expr = ''backup_repository_healthy == 0'';
                "for" = "15m";
                labels.severity = "critical";
                annotations = {
                  summary = "Backup repository unhealthy on {{ $labels.instance }}";
                  description = "Cannot access backup repository on {{ $labels.instance }} - check restic configuration";
                };
              }
              # pfSense backup stale (>36h)
              {
                alert = "PfsenseBackupStale";
                expr = ''pfsense_backup_age_seconds > 129600'';
                "for" = "1h";
                labels.severity = "warning";
                annotations = {
                  summary = "pfSense backup is stale";
                  description = "pfSense config backup is {{ $value | humanizeDuration }} old (threshold: 36h)";
                };
              }
              # pfSense backup critical (>72h)
              {
                alert = "PfsenseBackupCritical";
                expr = ''pfsense_backup_age_seconds > 259200'';
                "for" = "1h";
                labels.severity = "critical";
                annotations = {
                  summary = "pfSense backup is critically old";
                  description = "pfSense config backup is {{ $value | humanizeDuration }} old (threshold: 72h) - immediate attention required";
                };
              }
              # pfSense backup missing/failed
              {
                alert = "PfsenseBackupMissing";
                expr = ''pfsense_backup_status == 0'';
                "for" = "15m";
                labels.severity = "critical";
                annotations = {
                  summary = "pfSense backup failed";
                  description = "pfSense config backup job failed - check SSH connectivity to pfSense";
                };
              }
              # NAS VPS restic backup stale (>36h)
              {
                alert = "NasVpsBackupStale";
                expr = ''nas_backup_age_seconds{dataset=~"vps_(databases|services)"} > 129600'';
                "for" = "1h";
                labels.severity = "warning";
                annotations = {
                  summary = "NAS VPS backup stale: {{ $labels.dataset }}";
                  description = "Restic repo {{ $labels.dataset }} is {{ $value | humanizeDuration }} old (daily job, threshold: 36h)";
                };
              }
              # AINF-511: pushes run hourly 16:20-22:20 and skip silently while the NAS sleeps
              {
                alert = "VaultwardenDrPushStale";
                expr = "(time() - vaultwarden_dr_push_last_success_timestamp > 129600) or absent(vaultwarden_dr_push_last_success_timestamp)";
                "for" = "1h";
                labels.severity = "warning";
                annotations = {
                  summary = "Vaultwarden standby copy stale";
                  description = "No encrypted copy reached the NAS in 36h (or ever). journalctl -u vaultwarden-dr-push on VPS_PROD.";
                };
              }
              # nextcloud / immich run WEEKLY (Sunday evening, restic-backup-vps.nix)
              {
                alert = "NasVpsBackupStale";
                expr = ''nas_backup_age_seconds{dataset=~"vps_(nextcloud|immich)"} > 8 * 86400'';
                "for" = "1h";
                labels.severity = "warning";
                labels.schedule = "weekly";
                annotations = {
                  summary = "NAS VPS backup stale: {{ $labels.dataset }}";
                  description = "Restic repo {{ $labels.dataset }} is {{ $value | humanizeDuration }} old (weekly job, threshold: 8d)";
                };
              }
              # NAS workstation restic backup stale (>30h)
              # OVERLAP (AINF-631, 2026-12-01): WorkstationBackupStale below covers DESK and X13 too, from the
              # client's stamp, so one stale DESK/X13 backup raises both. Kept on purpose for now (server-side
              # truth: snapshot files really landed on the NAS); retire it once the new rule has run clean
              # for a while (Diego's call, AINF-631 decision 10).
              {
                # A laptop that was off all day has no backup to make; only alert when the
                # machine was up for a meaningful share of the last 24h and still didn't back up.
                alert = "NasWorkstationBackupStale";
                expr = ''(nas_backup_age_seconds{dataset="desk_home"} > 108000 and on() avg_over_time(up{job="desk_node"}[24h]) > 0.3)
                          or (nas_backup_age_seconds{dataset="x13_home"} > 108000 and on() avg_over_time(up{job="x13_node"}[24h]) > 0.3)'';
                "for" = "1h";
                labels.severity = "warning";
                annotations = {
                  summary = "NAS workstation backup stale: {{ $labels.dataset }}";
                  description = "Restic repo {{ $labels.dataset }} is {{ $value | humanizeDuration }} old (threshold: 30h) although the machine was up today";
                };
              }
              # AINF-631: per job (unit, user) from the workstation's own last-success stamp (restic.nix backup-age-metrics),
              # so DESK_A's two jobs (aga + akunito) and every laptop are covered without a restic key. The series come from
              # the machine itself: while it is off they go stale and nothing fires. A backup can only land while the machine
              # AND the NAS are both awake (NAS sleeps 23:00-16:00), so it fires only after >= 4 h of that overlap in the last
              # 24 h (24 ten-minute subquery steps; gated targets have no up series while offline, which counts as down).
              # OVERLAP: duplicates NasWorkstationBackupStale (above) for desk/x13; see the note there.
              # Tests: scripts/tests/backup-alerts-test.sh (promtool, synthetic series).
              {
                alert = "WorkstationBackupStale";
                expr = ''(time() - workstation_backup_last_success_timestamp_seconds) > 36 * 3600
                          and on(instance) (count_over_time((up{job=~".+_node"} == 1 and on() (max(up{job="nas_node"}) == 1))[24h:10m]) >= 24)'';
                "for" = "30m";
                labels.severity = "warning";
                annotations = {
                  summary = "Workstation backup stale: {{ $labels.instance }} {{ $labels.unit }} ({{ $labels.user }})";
                  description = "{{ $labels.unit }} on {{ $labels.instance }} last succeeded {{ $value | humanizeDuration }} ago (threshold: 36h) although the machine and the NAS were both up for 4h+ of the last 24h";
                };
              }
              {
                alert = "WorkstationBackupNeverSucceeded";
                expr = ''(time() - workstation_backup_stamp_missing_since_timestamp_seconds) > 36 * 3600
                          and on(instance) (count_over_time((up{job=~".+_node"} == 1 and on() (max(up{job="nas_node"}) == 1))[24h:10m]) >= 24)'';
                "for" = "30m";
                labels.severity = "warning";
                annotations = {
                  summary = "Workstation backup never succeeded: {{ $labels.instance }} {{ $labels.unit }} ({{ $labels.user }})";
                  description = "{{ $labels.unit }} on {{ $labels.instance }} has had no last-success stamp for {{ $value | humanizeDuration }} (missing key/password file, or every run fails)";
                };
              }
              # AINF-629: NAS-side forget --prune of the rest-server repos (system/app/restic-rest-server.nix). The textfile
              # keeps the last result until the next weekly run, so this stays up until a run succeeds.
              {
                alert = "ResticRestPruneFailed";
                expr = ''restic_rest_prune_last_run_ok == 0'';
                "for" = "15m";
                labels.severity = "warning";
                annotations = {
                  summary = "NAS-side restic prune failed: {{ $labels.repo }}";
                  description = "restic forget --prune of {{ $labels.repo }} failed on the NAS (journalctl -u restic-rest-prune); the append-only repo keeps growing until it succeeds";
                };
              }
              # Backstop for a publish that never happens (unit never started, publish itself failed, timer gone):
              # the weekly prune's last success then just ages. 0 = never succeeded.
              {
                alert = "ResticRestPruneStale";
                expr = ''time() - restic_rest_prune_last_success_timestamp_seconds > 8 * 86400'';
                "for" = "1h";
                labels.severity = "warning";
                annotations = {
                  summary = "NAS-side restic prune stale: {{ $labels.repo }}";
                  description = "No successful NAS-side forget --prune of {{ $labels.repo }} for {{ $value | humanizeDuration }} (weekly job, threshold: 8d); check restic-rest-prune.timer/.service on the NAS";
                };
              }
              # NAS backup missing (any repo). Since 2026-09-15 the exporter only writes status=0
              # when the ssh probe SUCCEEDED and found no snapshot files; an unreachable NAS keeps
              # the previous values and raises nas_backup_probe_failed instead (see below).
              {
                alert = "NasBackupMissing";
                expr = ''nas_backup_status == 0'';
                "for" = "15m";
                labels.severity = "critical";
                annotations = {
                  summary = "NAS backup repo missing: {{ $labels.dataset }}";
                  description = "Cannot find snapshot files in restic repo {{ $labels.dataset }} on NAS";
                };
              }
              # NAS backup probe failing while the NAS is up (ssh from the VPS refused/timing out).
              # During the NAS sleep window up{nas_node}==0 so this stays quiet; the exporter runs
              # hourly, so "for 2h" = two consecutive failed probes with the NAS awake.
              {
                alert = "NasBackupProbeFailed";
                expr = ''nas_backup_probe_failed == 1 and on() (up{job="nas_node"} == 1)'';
                "for" = "2h";
                labels.severity = "warning";
                annotations = {
                  summary = "NAS backup probe failing: {{ $labels.dataset }}";
                  description = "The VPS cannot ssh into the NAS to inspect restic repo {{ $labels.dataset }} although the NAS is up; nas_backup_* metrics are carried forward from the last good probe";
                };
              }
              # NAS offsite backup stale (VPS pulls from NAS, >36h)
              {
                alert = "NasOffsiteBackupStale";
                expr = ''(time() - nas_offsite_backup_last_success) > 129600'';
                "for" = "1h";
                labels.severity = "warning";
                annotations = {
                  summary = "NAS offsite backup stale: {{ $labels.exported_job }}";
                  description = "NAS→VPS offsite backup {{ $labels.exported_job }} last succeeded {{ $value | humanizeDuration }} ago (threshold: 36h)";
                };
              }
              # NAS offsite backup failed
              {
                alert = "NasOffsiteBackupFailed";
                expr = ''nas_offsite_backup_status == 0'';
                "for" = "15m";
                labels.severity = "critical";
                annotations = {
                  summary = "NAS offsite backup failed: {{ $labels.exported_job }}";
                  description = "NAS→VPS offsite backup {{ $labels.exported_job }} failed - check systemd journal for nas-backup-{{ $labels.exported_job }}";
                };
              }
              # NAS offsite backup has rsync warnings (silent coverage gap)
              {
                alert = "NasOffsiteBackupRsyncWarnings";
                expr = ''nas_offsite_backup_rsync_warnings > 0'';
                "for" = "15m";
                labels.severity = "warning";
                annotations = {
                  summary = "NAS offsite backup {{ $labels.exported_job }} has rsync warnings";
                  description = "{{ $value }} rsync_dir call(s) in nas-backup-{{ $labels.exported_job }} hit non-fatal errors. Restic snapshot succeeded but some source paths were not captured. Check journal for 'WARNING: rsync ... had errors'.";
                };
              }
            ];
          }
          {
            # NAS storage & health alerts (migrated from prometheus-graphite.nix)
            # Uses node_exporter metrics instead of Graphite
            name = "nas_alerts";
            rules = [
              # ZFS pool capacity warning (>80%)
              {
                alert = "NASPoolCapacityWarning";
                expr = ''(1 - node_filesystem_avail_bytes{job="nas_node",fstype="zfs",mountpoint=~"/mnt/(ssdpool|extpool)"} / node_filesystem_size_bytes{job="nas_node",fstype="zfs",mountpoint=~"/mnt/(ssdpool|extpool)"}) * 100 > 80'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "NAS pool {{ $labels.mountpoint }} capacity warning";
                  description = "Pool {{ $labels.mountpoint }} is at {{ $value | printf \"%.1f\" }}% capacity";
                };
              }
              # ZFS pool capacity critical (>90%)
              {
                alert = "NASPoolCapacityCritical";
                expr = ''(1 - node_filesystem_avail_bytes{job="nas_node",fstype="zfs",mountpoint=~"/mnt/(ssdpool|extpool)"} / node_filesystem_size_bytes{job="nas_node",fstype="zfs",mountpoint=~"/mnt/(ssdpool|extpool)"}) * 100 > 90'';
                "for" = "5m";
                labels.severity = "critical";
                annotations = {
                  summary = "NAS pool {{ $labels.mountpoint }} capacity critical";
                  description = "Pool {{ $labels.mountpoint }} is at {{ $value | printf \"%.1f\" }}% capacity - immediate attention required";
                };
              }
              # ZFS pool unhealthy
              {
                alert = "NASPoolUnhealthy";
                expr = ''node_zfs_zpool_state{job="nas_node",state="online"} == 0'';
                "for" = "2m";
                labels.severity = "critical";
                annotations = {
                  summary = "NAS ZFS pool {{ $labels.zpool }} unhealthy";
                  description = "Pool {{ $labels.zpool }} is not ONLINE - check pool status immediately";
                };
              }
              # Disk temperature warning (>45C)
              {
                alert = "NASDiskTempWarning";
                expr = ''node_hwmon_temp_celsius{job="nas_node"} * on(chip) group_left(chip_name) node_hwmon_chip_names{job="nas_node",chip_name="drivetemp"} > 45'';
                "for" = "10m";
                labels.severity = "warning";
                annotations = {
                  summary = "NAS disk temperature warning ({{ $labels.chip_name }} {{ $labels.chip }})";
                  description = "Disk {{ $labels.chip }} temperature is {{ $value | printf \"%.1f\" }}C";
                };
              }
              # Disk temperature critical (>55C)
              {
                alert = "NASDiskTempCritical";
                expr = ''node_hwmon_temp_celsius{job="nas_node"} * on(chip) group_left(chip_name) node_hwmon_chip_names{job="nas_node",chip_name="drivetemp"} > 55'';
                "for" = "5m";
                labels.severity = "critical";
                annotations = {
                  summary = "NAS disk temperature critical ({{ $labels.chip_name }} {{ $labels.chip }})";
                  description = "Disk {{ $labels.chip }} temperature is {{ $value | printf \"%.1f\" }}C - risk of hardware damage";
                };
              }
              # NAS memory high (>90%)
              {
                alert = "NASMemoryHigh";
                expr = ''(1 - node_memory_MemAvailable_bytes{job="nas_node"} / node_memory_MemTotal_bytes{job="nas_node"}) * 100 > 90'';
                "for" = "10m";
                labels.severity = "warning";
                annotations = {
                  summary = "NAS memory usage high";
                  description = "NAS memory usage is at {{ $value | printf \"%.1f\" }}%";
                };
              }
            ];
          }
          {
            name = "infrastructure_alerts";
            rules = [
              # Systemd service failed on any monitored host
              {
                alert = "SystemdServiceFailed";
                expr = ''node_systemd_unit_state{state="failed"} == 1'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "Systemd unit failed on {{ $labels.instance }}";
                  description = "Unit {{ $labels.name }} is in failed state on {{ $labels.instance }}";
                };
              }
              # Blackbox HTTP probe failure
              {
                alert = "BlackboxProbeFailed";
                expr = ''probe_success == 0'';
                "for" = "5m";
                labels.severity = "critical";
                annotations = {
                  summary = "Probe failed: {{ $labels.instance }}";
                  description = "HTTP/ICMP probe to {{ $labels.instance }} has been failing for 5 minutes";
                };
              }
              # High swap usage (memory pressure indicator).
              # Swap % must be the LEFT operand: `and` returns the left-hand value, so with the
              # old `(SwapTotal > 0) and (...)` order $value was SwapTotal in bytes ("4294963200%").
              # Cold pages parked in swap with plenty of RAM free (swappiness 10) are not pressure —
              # only alert when RAM is short too. SwapTotal=0 yields NaN > 50 = false, no guard needed.
              {
                alert = "HostSwapUsageHigh";
                expr = ''((node_memory_SwapTotal_bytes - node_memory_SwapFree_bytes) / node_memory_SwapTotal_bytes * 100 > 50) and (node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes * 100 < 20)'';
                "for" = "10m";
                labels.severity = "warning";
                annotations = {
                  summary = "Host {{ $labels.instance }} swap usage high";
                  description = "Swap usage on {{ $labels.instance }} is {{ $value | printf \"%.1f\" }}% with less than 20% RAM available (threshold: 50% swap)";
                };
              }
              # File descriptor exhaustion risk
              {
                alert = "HostFileDescriptorsHigh";
                expr = ''node_filefd_allocated / node_filefd_maximum * 100 > 80'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "Host {{ $labels.instance }} file descriptors high";
                  description = "File descriptor usage on {{ $labels.instance }} is {{ $value | printf \"%.1f\" }}% (threshold: 80%)";
                };
              }
            ];
          }
          {
            name = "app_exporter_alerts";
            rules = [
              # Application exporter target down
              {
                alert = "AppExporterTargetDown";
                expr = ''up{job=~".*_app"} == 0'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "Application exporter {{ $labels.instance }} is down";
                  description = "Cannot scrape metrics from {{ $labels.instance }} - check if the app and exporter are running";
                };
              }
            ];
          }
          {
            name = "autoupdate_alerts";
            rules = [
              # NixOS system auto-update failed
              {
                alert = "NixOSAutoUpdateFailed";
                expr = ''nixos_autoupdate_system_status == 0'';
                "for" = "15m";
                labels.severity = "warning";
                annotations = {
                  summary = "NixOS auto-update failed on {{ $labels.hostname }}";
                  description = "System auto-update failed on {{ $labels.hostname }} - check logs with 'journalctl -u nixos-autoupgrade'";
                };
              }
              # Home-manager auto-update failed
              {
                alert = "HomeManagerAutoUpdateFailed";
                expr = ''nixos_autoupdate_user_status == 0'';
                "for" = "15m";
                labels.severity = "warning";
                annotations = {
                  summary = "Home-manager auto-update failed on {{ $labels.hostname }}";
                  description = "User auto-update failed on {{ $labels.hostname }} - check logs with 'journalctl -u home-manager-autoupgrade'";
                };
              }
            ];
          }
          {
            name = "matrix_alerts";
            rules = [
              # Synapse down
              {
                alert = "SynapseDown";
                expr = ''up{job="synapse_app"} == 0'';
                "for" = "2m";
                labels.severity = "critical";
                annotations = {
                  summary = "Matrix Synapse is down";
                  description = "Cannot scrape Synapse metrics - Matrix server may be down";
                };
              }
              # Synapse high memory usage
              {
                alert = "SynapseHighMemory";
                expr = ''synapse_process_resident_memory_bytes > 2e9'';
                "for" = "10m";
                labels.severity = "warning";
                annotations = {
                  summary = "Synapse using high memory";
                  description = "Matrix Synapse is using {{ $value | humanize1024 }} of memory";
                };
              }
              # Federation queue backing up
              {
                alert = "SynapseFederationQueueHigh";
                expr = ''synapse_federation_send_events_queue > 1000'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "Federation queue backing up";
                  description = "Matrix federation queue has {{ $value }} events pending";
                };
              }
              # High request latency
              {
                alert = "SynapseHighLatency";
                # SyncRestServlet is the clients' long-poll (/sync?timeout=30000): 10s+ is normal there
                expr = ''histogram_quantile(0.99, sum by (servlet, le, node) (rate(synapse_http_server_response_time_seconds_bucket{servlet!~"SyncRestServlet|SlidingSyncRestServlet"}[5m]))) > 5'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "Synapse request latency high";
                  description = "99th percentile request latency is {{ $value | printf \"%.2f\" }} seconds";
                };
              }
            ];
          }
          {
            name = "database_alerts";
            rules = [
              # PostgreSQL exporter down
              {
                alert = "PostgreSQLDown";
                expr = ''up{job="postgresql_app"} == 0'';
                "for" = "2m";
                labels.severity = "critical";
                annotations = {
                  summary = "PostgreSQL exporter is down";
                  description = "Cannot scrape PostgreSQL metrics from {{ $labels.instance }} - database server may be down";
                };
              }
              # PostgreSQL too many connections
              {
                alert = "PostgreSQLConnectionsHigh";
                expr = ''(pg_stat_activity_count / pg_settings_max_connections) * 100 > 80'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "PostgreSQL connections high";
                  description = "PostgreSQL is using {{ $value | printf \"%.1f\" }}% of max connections";
                };
              }
              # PostgreSQL replication lag (if replicas exist)
              {
                alert = "PostgreSQLReplicationLag";
                expr = ''pg_replication_lag > 30'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "PostgreSQL replication lag";
                  description = "PostgreSQL replication is {{ $value | printf \"%.0f\" }} seconds behind";
                };
              }
              # MariaDB exporter down
              {
                alert = "MariaDBDown";
                expr = ''up{job="mariadb_app"} == 0'';
                "for" = "2m";
                labels.severity = "critical";
                annotations = {
                  summary = "MariaDB exporter is down";
                  description = "Cannot scrape MariaDB metrics from {{ $labels.instance }} - database server may be down";
                };
              }
              # MariaDB too many connections
              {
                alert = "MariaDBConnectionsHigh";
                expr = ''(mysql_global_status_threads_connected / mysql_global_variables_max_connections) * 100 > 80'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "MariaDB connections high";
                  description = "MariaDB is using {{ $value | printf \"%.1f\" }}% of max connections";
                };
              }
              # Redis exporter down
              {
                alert = "RedisDown";
                expr = ''up{job="redis_app"} == 0'';
                "for" = "2m";
                labels.severity = "critical";
                annotations = {
                  summary = "Redis exporter is down";
                  description = "Cannot scrape Redis metrics from {{ $labels.instance }} - Redis server may be down";
                };
              }
              # Redis memory usage high
              {
                alert = "RedisMemoryHigh";
                expr = ''(redis_memory_used_bytes / redis_memory_max_bytes) * 100 > 90'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "Redis memory usage high";
                  description = "Redis is using {{ $value | printf \"%.1f\" }}% of max memory";
                };
              }
              # Redis connected clients high
              {
                alert = "RedisClientsHigh";
                expr = ''redis_connected_clients > 500'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "Redis connected clients high";
                  description = "Redis has {{ $value | printf \"%.0f\" }} connected clients";
                };
              }
              # Database backup failed (from textfile exporter)
              # Daily backups - alert if failed or stale (>26 hours since last success)
              {
                alert = "PostgreSQLDailyBackupFailed";
                expr = ''postgresql_backup_daily_status == 0 or (time() - postgresql_backup_daily_last_success_timestamp) > 93600'';
                "for" = "30m";
                labels.severity = "warning";
                annotations = {
                  summary = "PostgreSQL daily backup failed or stale";
                  description = "PostgreSQL daily backup job failed or hasn't run in over 26 hours";
                };
              }
              {
                alert = "MariaDBDailyBackupFailed";
                expr = ''mariadb_backup_daily_status == 0 or (time() - mariadb_backup_daily_last_success_timestamp) > 93600'';
                "for" = "30m";
                labels.severity = "warning";
                annotations = {
                  summary = "MariaDB daily backup failed or stale";
                  description = "MariaDB daily backup job failed or hasn't run in over 26 hours";
                };
              }
              # Hourly backups - alert if stale (>2 hours since last success)
              {
                alert = "PostgreSQLHourlyBackupStale";
                expr = ''(time() - postgresql_backup_hourly_last_success_timestamp) > 7200'';
                "for" = "30m";
                labels.severity = "warning";
                annotations = {
                  summary = "PostgreSQL hourly backup stale";
                  description = "PostgreSQL hourly backup hasn't run in over 2 hours";
                };
              }
              {
                alert = "MariaDBHourlyBackupStale";
                # VPS runs this timer every 6h (mariadbHourlySchedule), not hourly
                expr = ''(time() - mariadb_backup_hourly_last_success_timestamp) > 25200'';
                "for" = "30m";
                labels.severity = "warning";
                annotations = {
                  summary = "MariaDB periodic backup stale";
                  description = "MariaDB periodic backup hasn't run in over 7 hours (schedule: every 6h)";
                };
              }
            ];
          }
          {
            # Host health from prometheus-host-health.nix textfiles + tailscale.nix
            name = "host_health_alerts";
            rules = [
              {
                alert = "DockerDaemonDown";
                expr = ''host_docker_daemon_up == 0'';
                "for" = "3m";
                labels.severity = "critical";
                annotations = {
                  summary = "Docker {{ $labels.mode }} daemon down on {{ $labels.node }}";
                  description = "The {{ $labels.mode }} docker daemon on {{ $labels.node }} is not active — every container it runs is down";
                };
              }
              # Failed units on hosts WITHOUT a native systemd collector (NAS: docker
              # node-exporter). "unless" drops nodes where SystemdServiceFailed already
              # sees the same unit, so a unit never alerts twice.
              {
                alert = "SystemdServiceFailed";
                expr = ''host_systemd_unit_failed{scope="system"} == 1 unless on(node, name) node_systemd_unit_state{state="failed"} == 1'';
                "for" = "5m";
                labels.severity = "warning";
                labels.source = "textfile"; # promtool lint: same name as the native rule needs a distinct label set
                annotations = {
                  summary = "Systemd unit failed on {{ $labels.node }}";
                  description = "Unit {{ $labels.name }} is in failed state on {{ $labels.node }}";
                };
              }
              {
                alert = "SystemdUserUnitFailed";
                expr = ''host_systemd_unit_failed{scope="user"} == 1'';
                "for" = "5m";
                labels.severity = "warning";
                annotations = {
                  summary = "User unit failed on {{ $labels.node }}";
                  description = "systemd --user unit {{ $labels.name }} ({{ $labels.user }}) is failed on {{ $labels.node }} — rootless docker stacks live here";
                };
              }
              {
                alert = "TailscaleDisconnected";
                expr = ''tailscale_backend_running{role="always_on"} == 0'';
                "for" = "5m";
                labels.severity = "critical";
                annotations = {
                  summary = "Tailscale disconnected on {{ $labels.node }}";
                  description = "tailscaled on {{ $labels.node }} is not in Running state (Headscale unreachable or needs login)";
                };
              }
              {
                alert = "TailscaleDisconnected";
                expr = ''tailscale_backend_running{role="roaming"} == 0'';
                "for" = "15m";
                labels.severity = "warning";
                annotations = {
                  summary = "Tailscale disconnected on {{ $labels.node }}";
                  description = "tailscaled on {{ $labels.node }} is not in Running state (Headscale unreachable or needs login)";
                };
              }
              # The two peers every always-on node must see. nas-aku is not in the
              # list: the NAS sleeps, and HostDown covers it while it should be awake.
              {
                alert = "TailscaleKeyPeerOffline";
                expr = ''tailscale_peer_online{role="always_on", hostname=~"pfsense|vps-prod"} == 0'';
                "for" = "5m";
                labels.severity = "critical";
                annotations = {
                  summary = "Tailscale peer {{ $labels.hostname }} offline as seen from {{ $labels.node }}";
                  description = "{{ $labels.node }} has not seen {{ $labels.hostname }} on the tailnet for 5 minutes";
                };
              }
              # "Not updated" = the active generation is old. install.sh and
              # autoSystemUpdate both create a generation, so both count.
              {
                alert = "SystemUpdateStale";
                expr = ''(time() - nixos_last_update_system_timestamp{role="always_on"}) > 14 * 86400'';
                "for" = "1h";
                labels.severity = "warning";
                labels.threshold = "14d";
                annotations = {
                  summary = "{{ $labels.node }} not updated for {{ $value | humanizeDuration }}";
                  description = "Active NixOS generation on {{ $labels.node }} is older than 14 days — run a deploy";
                };
              }
              {
                alert = "SystemUpdateStale";
                expr = ''(time() - nixos_last_update_system_timestamp{role="roaming"}) > 30 * 86400'';
                "for" = "1h";
                labels.severity = "warning";
                labels.threshold = "30d";
                annotations = {
                  summary = "{{ $labels.node }} not updated for {{ $value | humanizeDuration }}";
                  description = "Active NixOS generation on {{ $labels.node }} is older than 30 days — run a deploy";
                };
              }
              # ZFS health from the NAS textfile (pool health/fragmentation; node_zfs_zpool_state also exists for nas_node)
              {
                alert = "NASPoolDegraded";
                expr = ''nas_zfs_pool_healthy == 0'';
                "for" = "2m";
                labels.severity = "critical";
                annotations = {
                  summary = "ZFS pool {{ $labels.pool }} is not ONLINE";
                  description = "zpool list reports {{ $labels.pool }} degraded/faulted on {{ $labels.node }} — check zpool status before a disk is lost";
                };
              }
            ];
          }
          {
            # pfSense via SNMP (prometheus-snmp.nix): the only always-on box at home.
            # No pf* rules: BEGEMOT-PF-MIB (1.3.6.1.4.1.12325) is served by pfSense's
            # built-in bsnmpd, not by the NET-SNMP package we query — those OIDs come
            # back empty (verified 2026-09-11).
            name = "pfsense_alerts";
            rules = [
              {
                # prometheus-pfsense-pfstats.nix: the textfile is served forever, so a dead stream
                # shows as an old timestamp, not as missing data.
                alert = "PfSensePfStatsStale";
                expr = ''time() - pfsense_pf_last_success_timestamp > 300'';
                "for" = "5m";
                labels = { severity = "warning"; node = "vps"; };
                annotations = {
                  summary = "pfSense pf stats stream is stale";
                  description = "pfsense-pfstats on the VPS has not written for {{ $value | humanizeDuration }}; pfSense firewall panels are frozen.";
                };
              }
              {
                alert = "PfSenseUnreachable";
                expr = ''up{job="snmp_pfsense"} == 0'';
                "for" = "3m";
                labels.severity = "critical";
                annotations = {
                  summary = "pfSense not answering SNMP";
                  description = "The SNMP scrape of pfSense has failed for 3 minutes — router down, WireGuard tunnel down, or NET-SNMP stopped";
                };
              }
              # admin-up but oper-down: covers WAN, LAN trunk, tailscale0, tun_wg0 without naming them
              {
                alert = "PfSenseInterfaceDown";
                expr = ''ifOperStatus{job="snmp_pfsense"} == 2 and on(ifIndex) ifAdminStatus{job="snmp_pfsense"} == 1'';
                "for" = "3m";
                labels.severity = "critical";
                annotations = {
                  summary = "pfSense interface {{ $labels.ifDescr }} is down";
                  description = "{{ $labels.ifDescr }} is administratively up but has no link/operational status for 3 minutes";
                };
              }
              {
                alert = "PfSenseInterfaceErrors";
                expr = ''rate(ifInErrors{job="snmp_pfsense"}[5m]) + rate(ifOutErrors{job="snmp_pfsense"}[5m]) > 1'';
                "for" = "10m";
                labels.severity = "warning";
                annotations = {
                  summary = "pfSense interface {{ $labels.ifDescr }} has errors";
                  description = "{{ $labels.ifDescr }} is seeing {{ $value | printf \"%.1f\" }} errors/s (cable, SFP or duplex problem)";
                };
              }
              {
                alert = "PfSenseDiskSpaceLow";
                expr = ''hrStorageUsed{job="snmp_pfsense", hrStorageDescr="/"} / hrStorageSize{job="snmp_pfsense", hrStorageDescr="/"} * 100 > 85'';
                "for" = "15m";
                labels.severity = "warning";
                annotations = {
                  summary = "pfSense root filesystem {{ $value | printf \"%.0f\" }}% full";
                  description = "Logs or pkg cache filling / on pfSense";
                };
              }
              {
                alert = "PfSenseCPUHigh";
                expr = ''avg(hrProcessorLoad{job="snmp_pfsense"}) > 85'';
                "for" = "15m";
                labels.severity = "warning";
                annotations = {
                  summary = "pfSense CPU {{ $value | printf \"%.0f\" }}% for 15 minutes";
                  description = "Sustained CPU load on the router (IDS/IPS, VPN crypto or a flood)";
                };
              }
              {
                alert = "PfSenseMemoryLow";
                expr = ''memAvailReal{job="snmp_pfsense"} / memTotalReal{job="snmp_pfsense"} * 100 < 10'';
                "for" = "10m";
                labels.severity = "warning";
                annotations = {
                  summary = "pfSense free memory under 10%";
                  description = "Only {{ $value | printf \"%.1f\" }}% RAM available on pfSense";
                };
              }
            ];
          }
          # AINF-498 (2026-10-23): intrusion signals from the host-health textfile. Before this
          # group nothing alerted on sshd/Headscale auth failures, fail2ban bans or nginx 4xx
          # storms — the audit's own path sweep banned the home IP for 24 h and nobody was told.
          {
            # AINF-505: the build farm (VPS_PROD) feeds harmonia; a silent farm means every deploy compiles again.
            name = "build_farm";
            rules = [
              {
                alert = "NixFarmBuildFailed";
                expr = ''nix_farm_last_status == 0'';
                "for" = "10m";
                labels.severity = "warning";
                annotations = {
                  summary = "nix-farm: last build of {{ $labels.profile }} failed";
                  description = "See /var/lib/nix-farm/log on VPS_PROD (nix-farm status). Deploys of that profile fall back to compiling locally.";
                };
              }
              {
                alert = "NixFarmStale";
                expr = ''(time() - max(nix_farm_last_run_timestamp)) > 8 * 86400'';
                "for" = "30m";
                labels.severity = "warning";
                annotations = {
                  summary = "nix-farm has not run for 8 days";
                  description = "Timer nix-farm-poll on VPS_PROD stopped or origin unreachable.";
                };
              }
              {
                alert = "NixStoreSecretsCopies";
                expr = ''nix_store_secrets_copies > 0'';
                "for" = "2h";
                labels.severity = "critical";
                annotations = {
                  summary = "{{ $labels.instance }}: {{ $value }} decrypted dotfiles copies survive the hourly store sweep";
                  description = "nix store delete failed (path still alive). Find the referrer: nix-store --query --referrers <path>.";
                };
              }
              {
                alert = "NixFarmSourceLeak";
                expr = ''nix_farm_source_in_store == 1'';
                "for" = "5m";
                labels.severity = "critical";
                annotations = {
                  summary = "nix-farm: a decrypted copy of the dotfiles is still in /nix/store";
                  description = "The *-source path survived the post-build delete (keep-derivations? other referrer). harmonia serves any path by hash — remove it.";
                };
              }
            ];
          }
          {
            name = "intrusion_alerts";
            rules = [
              # No per-ban alert (removed 2026-10-26): ~10 scanner bans/day on Telegram, all 40 IPs of 14 days were
              # scanners (Opus audit). The house is protected by the wg0-endpoint ignorecommand, not by watching bans.
              {
                alert = "Fail2banBanWave";
                # host_f2b_new_bans_1h (no jail label), not increase(f2b_banned_total): the counter resets on every
                # fail2ban restart and the restored bans looked like a wave (2026-10-23 reboot).
                expr = ''host_f2b_new_bans_1h > 5'';
                # warning (2026-11-04, AINF-498 audit): fail2ban has already acted, nothing to do at 3 a.m.
                labels.severity = "warning";
                annotations = {
                  summary = "fail2ban ban wave: {{ $value | printf \"%.0f\" }} bans/h on {{ $labels.instance }}";
                  description = "Scan storm or brute force against the public vhosts.";
                };
              }
              {
                alert = "SshdAuthFailures";
                expr = ''host_sshd_auth_failures_1h > 10'';
                labels.severity = "warning";
                annotations = {
                  summary = "{{ $value }} sshd auth failures in 1 h on {{ $labels.instance }}";
                  description = "sshd is VPN-only on the VPS: failures mean a tailnet/wg0 peer or a misconfigured client is hammering it.";
                };
              }
              {
                alert = "HeadscaleAuthErrors";
                # From headscale's own :9191 counter (journal grep missed API-key 401s). 14-day max 45/h (2026-11-04).
                expr = ''sum(increase(http_requests_total{job="headscale",status=~"401|403"}[1h])) > 60'';
                labels.severity = "warning";
                annotations = {
                  summary = "{{ $value }} Headscale auth/registration errors in 1 h";
                  description = "Someone is probing /register, /key or /api/v1 on headscale.akunito.com (or a client is broken).";
                };
              }
              {
                alert = "SshdLoginUnknownSource";
                expr = ''host_sshd_accepted_unknown_1h > 0'';
                labels.severity = "critical";
                annotations = {
                  summary = "ssh login on {{ $labels.instance }} from a source outside the known admin set";
                  description = "A SUCCESSFUL login from an address not in sshKnownSources (journalctl _COMM=sshd-session | grep Accepted). Investigate now.";
                };
              }
              {
                # AINF-622: identity check, fires from a known address too. One alert per (user, key, source).
                alert = "SshdLoginUnknownKey";
                expr = ''host_sshd_unknown_key_logins_1h > 0'';
                labels.severity = "critical";
                annotations = {
                  summary = "ssh login on {{ $labels.instance }} as {{ $labels.user }} with a key not declared in its NixOS config";
                  description = "{{ $value }} accepted login(s) in 1 h: user {{ $labels.user }}, key {{ $labels.fingerprint }}, from {{ $labels.source }}. Not in users.users.*.openssh.authorizedKeys / initrd ssh keys (sshUnknownKeyAlertEnable). A key added by hand to a home authorized_keys file also lands here. Investigate now; if legitimate, declare the key in the profile.";
                };
              }
              {
                alert = "HeadscaleNodeAdded";
                expr = ''delta(headscale_nodestore_nodes[15m]) > 0'';
                labels.severity = "warning";
                annotations = {
                  summary = "A node joined the tailnet ({{ $value | printf \"%.0f\" }} new)";
                  description = "Expected for a new device or a guest invite; otherwise check `headscale nodes list` and /lost it.";
                };
              }
              {
                alert = "NginxLocalAuthFailures";
                expr = ''host_nginx_local_auth_fail_1h > 30'';
                labels.severity = "warning";
                annotations = {
                  summary = "{{ $value }} 401/403 on the *.local vhosts in 1 h";
                  description = "Someone on the tailnet/LAN is failing logins (tinyauth, app logins). /var/log/nginx/local-access.log has the host.";
                };
              }
              {
                alert = "JournalUploadStale";
                # 36 h: the NAS sleeps ~13 h a night; longer means the off-host copy stopped.
                expr = ''host_journal_upload_state_age > 129600 or host_journal_upload_state_age == -1'';
                "for" = "1h";
                labels.severity = "warning";
                annotations = {
                  summary = "Journal off-host copy stalled on {{ $labels.instance }}";
                  description = "systemd-journal-upload has not advanced its cursor for >36 h (or never). Check the unit and the NAS journal-remote.";
                };
              }
              {
                alert = "NginxClientErrorStorm";
                expr = ''host_nginx_4xx_1h > 500'';
                labels.severity = "warning";
                annotations = {
                  summary = "{{ $value }} nginx 4xx responses in 1 h on {{ $labels.instance }}";
                  description = "Scanner wave on the public vhost; fail2ban nginx-scanner should be banning — check its counters.";
                };
              }
              {
                alert = "TextfileMetricsStale";
                expr = ''time() - host_health_last_success_timestamp > 900'';
                "for" = "10m";
                labels.severity = "warning";
                annotations = {
                  summary = "host-health textfile stale on {{ $labels.instance }}";
                  description = "prometheus-host-health has not written for 15 min: every textfile-based alert above is blind.";
                };
              }
              {
                alert = "EgressAuditStale";
                expr = ''time() - egress_audit_last_success_timestamp > 90000'';
                labels.severity = "warning";
                annotations = {
                  summary = "egress-audit has not succeeded for > 25 h on {{ $labels.instance }}";
                  description = "The daily outbound-connection audit is broken again (it silently reported 0 for months before AINF-498).";
                };
              }
              {
                alert = "NixOSNewStableReleased";
                expr = ''nixos_newer_stable_available == 1'';
                "for" = "6h";
                labels.severity = "critical";
                annotations = {
                  summary = "NixOS {{ $labels.newest }} is out — flake.nix is still on nixos-{{ $labels.current }}";
                  description = "Bump nixpkgs-stable (+ home-manager-stable, Stylix) and deploy every profile within the overlap month: X13 → DESK → VPS (-b) → NAS → laptops. Runbook: /maintenance-review, docs/akunito/plans/nixos-26.05-bump-eval.md.";
                };
              }
              {
                alert = "NixpkgsStableChannelStale";
                expr = ''time() - nixos_nixpkgs_stable_last_modified > 45 * 86400'';
                labels.severity = "critical";
                annotations = {
                  summary = "nixpkgs-stable lock is {{ $value | humanizeDuration }} old";
                  description = "A stable branch that stops moving is EOL or abandoned (25.11 stopped on 2026-06-30 and the weekly auto-update kept reporting success — AINF-490). Bump the channel.";
                };
              }
            ];
          }
        ];
      }))
    ];
  };

  # Install frser-sqlite-datasource plugin if not present (community plugin, not in nixpkgs)
  # AINF-463: file_sd for onlineGate targets. tailscale status failing (tailscaled
  # down/starting) writes every group, i.e. falls back to plain static scraping.
  # Prometheus picks file changes up by inotify; cmp keeps it from re-reading
  # unchanged files every minute.
  systemd.services.prometheus-online-sd = lib.mkIf (gatedTargets != [ ]) {
    description = "Prometheus file_sd: scrape gated workstations only while tailscale sees them online";
    wantedBy = [ "multi-user.target" ];
    before = [ "prometheus.service" ];
    after = [ "tailscaled.service" ];
    serviceConfig = {
      Type = "oneshot";
      LogLevelMax = "notice"; # every-minute oneshot (AINF-467)
      StateDirectory = "prometheus-online-sd";
      StateDirectoryMode = "0755";
      ExecStart = pkgs.writeShellScript "prometheus-online-sd" ''
        set -o pipefail
        if online=$(${pkgs.tailscale}/bin/tailscale status --json 2>/dev/null \
            | ${pkgs.jq}/bin/jq -r '(.Peer // {})[] | select(.Online) | .HostName, ((.DNSName // "") | split(".")[0])'); then ok=1; else ok=0; online=""; fi
        # Headscale keeps a suspended laptop "Online" for ~20 min (no clean disconnect): the gate let Yoga
        # in and every scrape timed out — 12 tailscaled open-conn-track lines/min (2026-11-05, 39 % of its
        # log). A 3 s tailscale ping must answer too before the target is handed to Prometheus.
        reachable() { ${pkgs.coreutils}/bin/timeout 5 ${pkgs.tailscale}/bin/tailscale ping -c 1 --timeout 3s "$1" >/dev/null 2>&1; }
        w() {
          if [ "$ok" = 0 ] || { printf '%s\n' "$online" | ${pkgs.gnugrep}/bin/grep -qxF "$1" && reachable "$1"; }; then cat "$3"; else echo '[]'; fi > "${onlineSdDir}/$2.tmp"
          if ${pkgs.diffutils}/bin/cmp -s "${onlineSdDir}/$2.tmp" "${onlineSdDir}/$2"; then rm -f "${onlineSdDir}/$2.tmp"; else mv "${onlineSdDir}/$2.tmp" "${onlineSdDir}/$2"; fi
        }
        ${onlineSdEntries}
      '';
    };
  };
  systemd.timers.prometheus-online-sd = lib.mkIf (gatedTargets != [ ]) {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "20s";
      OnUnitActiveSec = "60s";
    };
  };

  systemd.services.grafana.preStart = lib.mkAfter ''
    PLUGIN_DIR="${config.services.grafana.dataDir}/plugins/frser-sqlite-datasource"
    if [ ! -d "$PLUGIN_DIR" ]; then
      ${config.services.grafana.package}/bin/grafana cli --pluginsDir "${config.services.grafana.dataDir}/plugins" plugins install frser-sqlite-datasource || true
    fi
  '';

  # Allow grafana to read the Vaultkeeper finance SQLite database
  # Default systemd sandboxing (ProtectHome=yes) blocks access to /home/
  # ACLs (set via activation script) restrict grafana to only the finance-data dir
  systemd.services.grafana.serviceConfig.ProtectHome = lib.mkForce false;

  # Grant grafana traverse/read access to the Vaultkeeper finance SQLite database
  # Must run as root (activation script) since grafana user can't setfacl on other users' dirs
  system.activationScripts.grafana-finance-db-access = lib.stringAfter [ "users" ] ''
    FINANCE_DB_DIR="/home/${userSettings.username}/.openclaw/finance-data"
    if [ -d "$FINANCE_DB_DIR" ]; then
      ${pkgs.acl}/bin/setfacl -m u:grafana:x /home/${userSettings.username} || true
      ${pkgs.acl}/bin/setfacl -m u:grafana:x /home/${userSettings.username}/.openclaw || true
      ${pkgs.acl}/bin/setfacl -m u:grafana:rx "$FINANCE_DB_DIR" || true
    fi
  '';

  # Create textfile directory for custom metrics (auto-update status, backup status)
  # Mode 0775 allows group write access for user update scripts (wheel group)
  systemd.tmpfiles.rules = [
    "d /var/lib/prometheus-node-exporter/textfile 0775 root wheel -"
  ];

  # Pocket ID OIDC client secret → read by Grafana at runtime via $__file{}.
  # Rendered by install.sh outside the store (AINF-503), not via environment.etc.
  homelab.secretFiles."grafana-oauth-client-secret" = lib.mkIf oauthEnabled {
    text = systemSettings.grafanaOauthClientSecret or "";
    mode = "0440";
    user = "root";
    group = "grafana";
  };
  # security.secret_key (see settings.security above). No `or ""` on purpose: an empty key would make Grafana re-encrypt datasource secrets under a new key and lock the old ones out.
  homelab.secretFiles."grafana-secret-key" = {
    text = systemSettings.grafanaSecretKey;
    mode = "0440";
    user = "root";
    group = "grafana";
  };

  # Copy dashboard JSON files to /etc/grafana-dashboards for provisioning
  # Also provisions Prometheus htpasswd if basic auth is configured
  environment.etc = {
    # Prometheus HTTP Basic Auth (for nginx-local vhost)
    "nginx/auth/prometheus.htpasswd" = lib.mkIf ((systemSettings.prometheusBasicAuthHtpasswd or null) != null) {
      text = systemSettings.prometheusBasicAuthHtpasswd;
      mode = "0640";
      user = "root";
      group = config.services.nginx.group;
    };
    # Custom dashboards
    "grafana-dashboards/custom/wireguard.json".source = ./grafana-dashboards/custom/wireguard.json;
    "grafana-dashboards/custom/nas.json".source = ./grafana-dashboards/custom/nas.json;
    "grafana-dashboards/custom/pfsense.json".source = ./grafana-dashboards/custom/pfsense.json;
    "grafana-dashboards/custom/infrastructure-status.json".source = ./grafana-dashboards/custom/infrastructure-status.json;
    "grafana-dashboards/custom/infrastructure-overview.json".source = ./grafana-dashboards/custom/infrastructure-overview.json;
    "grafana-dashboards/custom/public-infrastructure-overview.json".source = ./grafana-dashboards/custom/public-infrastructure-overview.json;
    "grafana-dashboards/custom/database-overview.json".source = ./grafana-dashboards/custom/database-overview.json;
    "grafana-dashboards/custom/database-deep-dive.json".source = ./grafana-dashboards/custom/database-deep-dive.json;
    "grafana-dashboards/custom/tailscale.json".source = ./grafana-dashboards/custom/tailscale.json;
    "grafana-dashboards/custom/finance-budget-cycle.json".source = ./grafana-dashboards/custom/finance-budget-cycle.json;
    "grafana-dashboards/custom/finance-budget-comparison.json".source = ./grafana-dashboards/custom/finance-budget-comparison.json;
    "grafana-dashboards/custom/finance-savings.json".source = ./grafana-dashboards/custom/finance-savings.json;
    "grafana-dashboards/custom/finance-investments.json".source = ./grafana-dashboards/custom/finance-investments.json;
    "grafana-dashboards/custom/finance-fire.json".source = ./grafana-dashboards/custom/finance-fire.json;
    # Community dashboards
    "grafana-dashboards/community/node-exporter-full.json".source = ./grafana-dashboards/community/node-exporter-full.json;
    "grafana-dashboards/community/docker-cadvisor.json".source = ./grafana-dashboards/community/docker-cadvisor.json;
    "grafana-dashboards/community/blackbox-exporter.json".source = ./grafana-dashboards/community/blackbox-exporter.json;
    "grafana-dashboards/community/docker-system-monitoring.json".source = ./grafana-dashboards/community/docker-system-monitoring.json;
  };

  # Nginx reverse proxy with SSL
  services.nginx = {
    enable = true;
    defaultHTTPListenPort = 80;
    defaultSSLListenPort = 443;

    # Security headers for all vhosts (SEC-AUDIT-001)
    appendHttpConfig = ''
      add_header X-Frame-Options "SAMEORIGIN" always;
      add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    '';

    virtualHosts = lib.mkMerge [
      # Grafana - public access via Cloudflare Tunnel (HTTP - TLS terminated by Cloudflare)
      {
        "grafana.${publicDomain}" = {
          listenAddresses = [ "127.0.0.1" ]; # Only cloudflared reaches this (SEC-AUDIT-001)
          locations."/" = {
            proxyPass = "http://127.0.0.1:${toString config.services.grafana.settings.server.http_port}";
            proxyWebsockets = true;
            recommendedProxySettings = true;
          };
        };
      }

      # Local SSL vhosts (requires shared certs from Proxmox — not available on VPS)
      (lib.mkIf localSslEnable {
        # Grafana - main monitoring UI (local access with SSL)
        "${config.services.grafana.settings.server.domain}" = {
          onlySSL = true;
          sslCertificate = "/mnt/shared-certs/${wildcardLocal}.crt";
          sslCertificateKey = "/mnt/shared-certs/${wildcardLocal}.key";
          sslTrustedCertificate = "/mnt/shared-certs/${wildcardLocal}.crt";
          locations."/" = {
            proxyPass = "http://127.0.0.1:${toString config.services.grafana.settings.server.http_port}";
            proxyWebsockets = true;
            recommendedProxySettings = true;
          };
        };

        # Prometheus - metrics API (protected with basic auth + IP whitelist)
        "prometheus.${wildcardLocal}" = {
          onlySSL = true;
          sslCertificate = "/mnt/shared-certs/${wildcardLocal}.crt";
          sslCertificateKey = "/mnt/shared-certs/${wildcardLocal}.key";
          sslTrustedCertificate = "/mnt/shared-certs/${wildcardLocal}.crt";
          basicAuthFile = "/etc/nginx/auth/prometheus.htpasswd";
          locations."/" = {
            proxyPass = "http://127.0.0.1:${toString config.services.prometheus.port}";
            proxyWebsockets = true;
            recommendedProxySettings = true;
            # IP whitelist: Only allow access from local LAN and WireGuard tunnel
            extraConfig = ''
              allow 192.168.8.0/24;   # Main LAN
              allow 172.26.5.0/24;    # WireGuard tunnel
              allow 127.0.0.1;        # Localhost
              deny all;
            '';
          };
        };
      })
    ];
  };
}
