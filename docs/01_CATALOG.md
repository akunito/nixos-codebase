⚠️ **AUTO-GENERATED**: Do not edit manually. Regenerate with `python3 scripts/generate_docs_index.py`

# Documentation Catalog

This catalog provides a hierarchical navigation tree for AI context retrieval.
Prefer routing via `docs/00_ROUTER.md`, then consult this file if you need the full listing.

## Flake Architecture

- **flake.nix**: Main flake entry point defining inputs and outputs
- **lib/flake-base.nix**: Base flake module shared by all profiles
- **lib/defaults.nix**: Default system and user settings
- **flake.nix**: Profile-specific flake configuration

## Profiles

- **profiles/DESK-config.nix**: DESK Profile Configuration
- **profiles/DESK_A-config.nix**: DESK_A Profile Configuration — Aga's desktop (hostname: nixosagadesk)
- **profiles/DESK_A_AKU-config.nix**: DESK_A_AKU — Diego's (akunito) Home Manager on DESK_A. HOME MANAGER ONLY (homeManagerOnly = true: its
- **profiles/DESK_A_DEV-config.nix**: DESK_A_DEV — unattended dev/test box for winsub (hostname: nixosakudev)
- **profiles/DESK_VMDESK-config.nix**: DESK_VMDESK Profile Configuration (nixosdesk)
- **profiles/DESK_W11-config.nix**: DESK_W11 — NixOS-WSL inside Windows 11 on the DESK box (dual boot).
- **profiles/LAPTOP_A-config.nix**: LAPTOP_A Profile Configuration (nixosaga)
- **profiles/LAPTOP_X13-config.nix**: LAPTOP_X13 Profile Configuration (nixosx13aku)
- **profiles/LAPTOP_YOGA-config.nix**: LAPTOP_YOGA Profile Configuration (nixosyogaaga)
- **profiles/LXC-base-config.nix**: LXC Base Profile Configuration
- **profiles/NAS_PROD-config.nix**: NAS_PROD Profile Configuration
- **profiles/VPS-base-config.nix**: VPS Base Profile Configuration
- **profiles/VPS_PROD-config.nix**: VPS_PROD Profile Configuration
- **profiles/archived/DESKold-config.nix**: DESKold Profile Configuration (Backup of DESK with Plasma 6 + ungoogled-chromium)
- **profiles/archived/LXC_HOME-config.nix**: LXC_HOME Profile Configuration
- **profiles/archived/LXC_database-config.nix**: LXC_database Profile Configuration
- **profiles/archived/LXC_liftcraftTEST-config.nix**: LXC liftcraftTEST Profile Configuration
- **profiles/archived/LXC_mailer-config.nix**: LXC mailer Profile Configuration
- **profiles/archived/LXC_matrix-config.nix**: LXC_matrix Profile Configuration
- **profiles/archived/LXC_monitoring-config.nix**: LXC_monitoring Profile Configuration
- **profiles/archived/LXC_plane-config.nix**: LXC Default Profile Configuration
- **profiles/archived/LXC_portfolioprod-config.nix**: LXC portfolioprod Profile Configuration
- **profiles/archived/LXC_proxy-config.nix**: LXC_proxy Profile Configuration
- **profiles/archived/LXC_tailscale-config.nix**: LXC_tailscale Profile Configuration
- **profiles/archived/VMHOME-config.nix**: VMHOME Profile Configuration
- **profiles/archived/WSL-config.nix**: WSL Profile Configuration

## System Modules

### App

- **system/app/adb.nix**: Android Debug Bridge (adb / fastboot) host support
- **system/app/ai-presets.nix**: NAS 3090 preset manager (plan docs/akunito/plans/nas-3090-ai-presets.md, F1). *Enabled when:* `cfg.aiPresetsDefault or "off"`
- **system/app/ai-presets/ini.nix**: aiPresets (Nix data, see ai-presets.nix) -> llama-server router-mode preset INI
- **system/app/akucraft-status-bot.nix**: AkuCraft Telegram bot (announcements + group commands) *Enabled when:* `status + commands`
- **system/app/alertmanager.nix**: Alertmanager — the piece that was missing between Prometheus and Telegram *Enabled when:* `168h`
- **system/app/amdgpu-pin-check.nix**: amdgpu-pin-check (AINF-616): weekly check whether the pinned AMD GPU kernel + linux-firmware (nixpkgs-amdgpu, *Enabled when:* `s.amdgpuPinCheckEnable or false`
- **system/app/appimage.nix**: System module: appimage.nix
- **system/app/archived/prometheus-graphite.nix**: Graphite Exporter for TrueNAS Metrics *Enabled when:* `systemSettings.prometheusGraphiteEnable or false`
- **system/app/babybuddy-link.nix**: Baby Buddy "Login with Pocket ID" link service for our Android build (AINF-572).
- **system/app/babybuddy-notify.nix**: Baby Buddy daily digest + feed-gap alert (AINF-578 phase 6, plan docs/akunito/plans/babybuddy-fork-evolution.md). *Enabled when:*
   - `digestOn || gapOn`
   - `svc { description = "Baby Buddy daily digest to Telegram (IRIN)"; serviceConfig = { ExecStart = "${pkg}/bin/babybuddy-notify digest"; # retry every 10 min; after ~2 h the start limit is hit and the unit stays failed (SystemdServiceFailed + OnFailure). # A run is bounded by the script's 120 s docker exec timeout: 13 × (10 min + 2 min) < 6 h, so the limit is reached # even when every run times out (a 150 min window would never fill with slow runs: Opus audit 2026-11-23). Restart = "on-failure"; RestartSec = "10min"; RestartMode = "direct"; # OnFailure only when the start limit is hit, not per retried attempt (measured 2026-10-27) TimeoutStartSec = "5min"; }; unitConfig = { StartLimitIntervalSec = "6h"; StartLimitBurst = 13; }; }`
   - `svc { description = "Baby Buddy feed-gap alert to Telegram (IRIN)"; # exits 1 only on the 3rd failed run in a row (the unit fails once → OnFailure + SystemdServiceFailed), then counts # quietly until a run succeeds: a deploy or a long restart does not page every 10 minutes serviceConfig = { ExecStart = "${pkg}/bin/babybuddy-notify feedgap"; TimeoutStartSec = "5min"; }; }`
- **system/app/babybuddy-notify/package.nix**: babybuddy-notify (AINF-578 phase 6): host step of the Baby Buddy digest / feed-gap alert, + shared tgcommon; unit
- **system/app/cf-access-verify.nix**: Cloudflare Access JWT verifier for nginx auth_request (2026-12-08). Public vhosts published through the
- **system/app/claude-mcp-env.nix**: /etc/secrets/claude-mcp.env: the Claude Code MCP credentials outside the world-readable store (AINF-504). *Enabled when:* `vars != { }`
- **system/app/claude-sync-client.nix**: claude-sync, system side of a client (AINF-664; user side: user/app/claude-code/claude-sync.nix). *Enabled when:* `systemSettings.claudeSyncEnable or false`
- **system/app/claude-sync-hub.nix**: claude-sync hub — the always-on side of Claude Code state sync (VPS_PROD). *Enabled when:* `k: "restrict,command=\"${shell}/bin/claude-sync-shell\" ${k}"`
- **system/app/cloudflared-bin.nix**: AINF-458 (2026-10-22): eight eMudhra intermediate CA keys were compromised; cloudflared
- **system/app/cloudflared.nix**: Cloudflare Tunnel Service (Remotely Managed) *Enabled when:* `systemSettings.cloudflaredEnable or false`
- **system/app/daneel-lab.nix**: Daneel's second real host for its two-machine runs (AINF-663): a lab account, `daneelLabUser`, on a machine of someone else's. Nothing *Enabled when:* `k: builtins.match "(ssh-ed25519|ecdsa-sha2-nistp[0-9]+|ssh-rsa) [A-Za-z0-9+/=]+( [^\"\n]*)?" k != null`
- **system/app/database-backup.nix**: Database Backup Module *Enabled when:*
   - `lib.mkIf cfg.postgresqlEnable { systemd.services.postgresql-backup = { description = "PostgreSQL Database Daily Backup"; after = [ "postgresql.service" ] ++ lib.optional cfg.redisBgsave "redis-pre-backup-bgsave.service"; wants = lib.optional cfg.redisBgsave "redis-pre-backup-bgsave.service"; requires = [ "postgresql.service" ]; serviceConfig = { Type = "oneshot"; ExecStart = postgresqlBackupScript; User = "root"; Group = "root"; # Security hardening PrivateTmp = true; ProtectSystem = "strict"; ReadWritePaths = [ cfg.location "/var/lib/prometheus-node-exporter" ]; }; }; systemd.timers.postgresql-backup = { description = "PostgreSQL Database Daily Backup Timer"; wantedBy = [ "timers.target" ]; timerConfig = { OnCalendar = cfg.startAt; Persistent = true; RandomizedDelaySec = "5m"; }; }; # Create backup directory systemd.tmpfiles.rules = [ "d ${cfg.location}/postgresql/daily 0750 root root -" ]; }`
   - `cfg.postgresqlEnable && cfg.hourlyEnable`
   - `lib.mkIf (cfg.mariadbEnable && cfg.hourlyEnable) { systemd.services.mariadb-backup-hourly = { description = "MariaDB Database Hourly Backup"; after = [ "mysql.service" ] ++ lib.optional cfg.redisBgsave "redis-pre-backup-bgsave.service"; wants = lib.optional cfg.redisBgsave "redis-pre-backup-bgsave.service"; requires = [ "mysql.service" ]; serviceConfig = { Type = "oneshot"; ExecStart = mariadbBackupHourlyScript; User = "root"; Group = "root"; # Security hardening PrivateTmp = true; ProtectSystem = "strict"; ReadWritePaths = [ cfg.location "/var/lib/prometheus-node-exporter" ]; }; }; systemd.timers.mariadb-backup-hourly = { description = "MariaDB Database Periodic Backup Timer"; wantedBy = [ "timers.target" ]; timerConfig = { OnCalendar = cfg.mariadbHourlySchedule; Persistent = true; RandomizedDelaySec = "2m"; }; }; # Create hourly backup directory systemd.tmpfiles.rules = [ "d ${cfg.location}/mariadb/hourly 0750 root root -" ]; }`
   - `cfg.postgresqlEnable || cfg.mariadbEnable`
- **system/app/database-secrets.nix**: Database Secrets Module *Enabled when:*
   - `AINF-503`
   - `(systemSettings.postgresqlServerEnable or false) && (systemSettings.dbPlanePassword or "") != ""`
   - `(systemSettings.postgresqlServerEnable or false) && (systemSettings.dbLiftcraftPassword or "") != ""`
   - `(systemSettings.postgresqlServerEnable or false) && (systemSettings.dbMatrixPassword or "") != ""`
   - `(systemSettings.postgresqlServerEnable or false) && (systemSettings.dbMinifluxPassword or "") != ""`
   - `(systemSettings.postgresqlServerEnable or false) && (systemSettings.dbLinkwardenPassword or "") != ""`
   - `(systemSettings.postgresqlServerEnable or false) && (systemSettings.dbRyotPassword or "") != ""`
   - `(systemSettings.postgresqlServerEnable or false) && (systemSettings.dbBabybuddyPassword or "") != ""`
   - `(systemSettings.postgresqlServerEnable or false) && (systemSettings.dbVaultwardenPassword or "") != ""`
   - `(systemSettings.postgresqlServerEnable or false) && (systemSettings.dbN8nPassword or "") != ""`
   - `(systemSettings.mariadbServerEnable or false) && (systemSettings.dbNextcloudPassword or "") != ""`
   - `(systemSettings.redisServerEnable or false) && (systemSettings.redisServerPassword or "") != ""`
   - `(systemSettings.postfixRelayEnable or false) && (systemSettings.postfixRelaySmtpUser or "") != ""`
- **system/app/docker-rootless-maintenance.nix**: Rootless Docker daemon maintenance — shared by every profile that sets *Enabled when:* `uid 175`
- **system/app/docker-rootless-workstation.nix**: Rootless Docker as the default daemon on workstations (DESK, LAPTOP_X13) — *Enabled when:*
   - `docker-firewall.nix`
   - `(systemSettings.dockerRootlessWaitTailnetSeconds or 0) > 0 && (systemSettings.tailscaleEnable or false)`
- **system/app/docker.nix**: dockerRootRequiresSudo (workstations, AINF-407): the root daemon is the *Enabled when:*
   - `userSettings.dockerEnable == true`
   - `userSettings.dockerEnable == true && !(userSettings.dockerRootRequiresSudo or false)`
- **system/app/docs-sites.nix**: Private-repo documentation sites, published from git without a system rebuild. *Enabled when:* `name: _: { isSystemUser = true; group = name; # The git-crypt key file is shared between sites, so it cannot be owned by one # publisher at 0400. It belongs to group `docs-crypt` (0440) and every publisher # is a member — see the service doc for the one-time chgrp. extraGroups = [ "docs-crypt" ]; home = "/var/lib/${name}"; description = "${name} site publisher"; }`
- **system/app/flatpak.nix**: Need some flatpaks
- **system/app/game-isolation.nix**: AINF-709: third-party Windows games run as their own unprivileged user `games`, never as the human. Imported only with systemSettings.gameIsolationEnable. *Enabled when:* `AINF-709`
- **system/app/gamemode.nix**: When the local LLM is enabled, lock it out for the duration of a game so *Enabled when:*
   - `systemSettings.gamemodeEnable == true`
   - `systemSettings.gpuType == "amd"`
- **system/app/gamesaves-client.nix**: Game save sync, system side of a client (AINF-579; user side: user/app/games/gamesaves-sync.nix). *Enabled when:* `userSettings.gameSavesSyncEnable or false`
- **system/app/gamesaves-hub.nix**: Game save hub (AINF-579): the NAS side of the ~/GameSaves sync. Each client machine/user has its own *Enabled when:* `systemSettings.gameSavesHubEnable or false`
- **system/app/gitea-rehearsal.nix**: Gitea 28 rehearsal instance — AINF-638, docs/akunito/plans/gitea-28-migration-runbook.md (§4). Throwaway. *Enabled when:*
   - `(systemSettings.giteaRehearsalEnable or false) && (systemSettings.giteaEnable or false)`
   - `17.12`
   - `rehearsal`
- **system/app/gitea.nix**: Gitea — self-hosted git for PRIVATE projects (AINF, 2026-10-15) *Enabled when:*
   - `systemSettings.giteaEnable or false`
   - `2026-10-24`
   - `!mirrorEnable`
   - `stateDir != "/var/lib/gitea"`
- **system/app/grafana.nix**: Grafana & Prometheus Monitoring Stack *Enabled when:*
   - `uses local postfix relay`
   - `{ enabled = true; name = "Pocket ID"; icon = "signin"; client_id = oauthClientId; client_secret = "$__file{/etc/secrets/grafana-oauth-client-secret}"; scopes = "openid email profile groups"; # groups claim = Pocket ID group names (v2.19.1 claims_service.go) auth_url = "https://auth.${publicDomain}/authorize"; token_url = "https://auth.${publicDomain}/api/oidc/token"; api_url = "https://auth.${publicDomain}/api/oidc/userinfo"; use_pkce = true; login_attribute_path = "preferred_username"; email_attribute_path = "email"; name_attribute_path = "name"; # AINF-644 (2026-12-07): no sign-up. With true, every Pocket ID account (Aga's included) became a Viewer on first # login, and in Grafana OSS every Viewer can POST raw SQL to the Finance SQLite datasource via /api/ds/query. # Existing users log in through their user_auth row (auth_id = Pocket ID sub: recreating the Pocket ID account # locks it out). No email/login fallback (oauth_allow_insecure_email_lookup off), so a user an admin creates by # hand is NOT matched either: a new account needs a one-off deploy with true (Grafana 13.0.13 user_sync.go). allow_sign_up = false; } // lib.optionalAttrs (oauthAdminGroup != "") { # Members of grafanaOauthAdminGroup → org Admin, re-synced on every login (the Viewer branch only matters if # allowed_groups below is ever dropped). role_attribute_path = oauthRolePath; # Only grafanaOauthAdminGroup may log in at all: Grafana 13.0.13 validateUserAccess → isGroupMember rejects # before the user is looked up or created. Without groups_attribute_path the group list is empty and every # OAuth login is rejected. groups_attribute_path = "groups"; allowed_groups = oauthAdminGroup; }`
   - `gatedTargets != [ ]`
   - `see settings.security above`
   - `(systemSettings.prometheusBasicAuthHtpasswd or null) != null`
   - `local access with SSL`
- **system/app/headscale-node-admin.nix**: headscale-node-admin — the bot's narrow handle on tailnet nodes (AINF-496, 2026-11-04) *Enabled when:* `what `sudo headscale-node-admin` resolves to`
- **system/app/headscale.nix**: Headscale — Self-hosted Tailscale Coordination Server *Enabled when:*
   - `systemSettings.headscaleEnable or false`
   - `2026-10-23`
   - `ACME challenge`
- **system/app/healthchecks-ping.nix**: healthchecks.io dead-man's switch (AINF-368 F5) *Enabled when:* `url != ""`
- **system/app/homelab-docker.nix**: Homelab Docker Stacks - Systemd service to start docker-compose stacks on boot *Enabled when:*
   - `systemSettings.homelabDockerEnable or false`
   - `(systemSettings.financeUser or "") != ""`
   - `journal: 2026-09-09 17:57, 18:22, 2026-09-10 18:06`
   - `systemSettings.notificationOnFailureEnable or false`
- **system/app/infra-bot.nix**: Infra Alerts Telegram bot (AINF-368) — runs on the monitoring server (VPS_PROD) *Enabled when:* `relay + commands`
- **system/app/infra-notify.nix**: infra-notify — deploy announcements + post-deploy check for "Infra Alerts"
- **system/app/infra-restart.nix**: infra-restart — the one write action the Infra Alerts bot may perform (AINF-368 F4) *Enabled when:* `what `sudo infra-restart` # resolves to`
- **system/app/journal-offhost.nix**: Off-host copy of the journal (AINF-498, 2026-11-04, Opus-audited). *Enabled when:*
   - `s.journalUploadEnable or false`
   - `s.journalRemoteEnable or false`
- **system/app/litellm.nix**: LiteLLM — OpenAI-compatible LLM gateway (AkuCraft AI backend). *Enabled when:* `verified 2026-08-18 — two # days of villager traffic logged with this ON, zero conversations # recorded`
- **system/app/llama-server.nix**: Local LLM inference server — llama.cpp `llama-server`, Vulkan backend, *Enabled when:*
   - `got \"${backend}\"`
   - `never through a derivation`
   - `apiKeySecret != ""`
- **system/app/llama-wake-proxy.nix**: Wake-and-wait proxy for the DESK local LLM. *Enabled when:* `WoL via pfSense API`
- **system/app/lock-rollout.nix**: `lock-rollout` (AINF-637, docs/akunito/plans/lock-rollout.md §4): forced flake.lock rollout DESK → NAS_PROD → VPS_PROD. *Enabled when:* `systemSettings.lockRolloutEnable or false`
- **system/app/mariadb.nix**: MariaDB Server Module *Enabled when:*
   - `including exporter user if monitoring enabled`
   - `systemSettings.prometheusMariadbExporterEnable or false`
- **system/app/nas-services.nix**: NAS-specific services module *Enabled when:*
   - `nasEnabled && config.fsType == "zfs"`
   - `lib.mkMerge [ { # ======================================================================== # Kernel modules — drivetemp for SATA disk temperature via hwmon # ======================================================================== boot.kernelModules = [ "drivetemp" ]; boot.kernelParams = lib.optional ((systemSettings.nasAhciMaskPortMap or null) != null) "ahci.mask_port_map=${systemSettings.nasAhciMaskPortMap}"; environment.systemPackages = lib.optional (onDemandProjects != [ ]) nasSvc ++ lib.optional sweepEnable nasSweep; # ======================================================================== # Textfile collector directory for Docker node-exporter # ======================================================================== # The NAS runs node-exporter as a Docker container (not NixOS-native). # This directory is bind-mounted into the container so NixOS systemd # services can write .prom files that node-exporter exposes. systemd.tmpfiles.rules = [ "d /var/lib/prometheus-node-exporter/textfile 0775 root wheel -" ]; # ======================================================================== # ZFS pool metrics textfile collector # ======================================================================== # Writes pool-level metrics (size, allocated, free, fragmentation, health) # to a .prom file for node-exporter's textfile collector. # Replaces the old SSH-based truenas-zfs-exporter that pushed to Graphite. systemd.services.nas-zfs-pool-metrics = { description = "ZFS pool metrics for Prometheus textfile collector"; after = [ "zfs-mount.service" ]; path = [ config.boot.zfs.package pkgs.coreutils pkgs.gawk ]; serviceConfig = { Type = "oneshot"; ExecStart = pkgs.writeShellScript "nas-zfs-pool-metrics" '' set -euo pipefail OUTFILE="/var/lib/prometheus-node-exporter/textfile/zfs_pools.prom" TMPFILE="$OUTFILE.tmp" cat > "$TMPFILE" << 'HEADER' # HELP nas_zfs_pool_size_bytes Total size of ZFS pool in bytes # TYPE nas_zfs_pool_size_bytes gauge # HELP nas_zfs_pool_allocated_bytes Allocated space in ZFS pool in bytes # TYPE nas_zfs_pool_allocated_bytes gauge # HELP nas_zfs_pool_free_bytes Free space in ZFS pool in bytes # TYPE nas_zfs_pool_free_bytes gauge # HELP nas_zfs_pool_fragmentation ZFS pool fragmentation percentage # TYPE nas_zfs_pool_fragmentation gauge # HELP nas_zfs_pool_healthy ZFS pool health (1=ONLINE, 0=degraded/faulted) # TYPE nas_zfs_pool_healthy gauge HEADER # zpool list -Hp columns: name, size, alloc, free, ckpoint, expandsz, frag%, cap%, dedup, health, altroot zpool list -Hp | while IFS=$'\t' read -r name size alloc free _ _ frag _ _ health _; do [ -z "$name" ] && continue # Handle OFFLINE pools with null values [ "$size" = "-" ] || [ -z "$size" ] && size=0 [ "$alloc" = "-" ] || [ -z "$alloc" ] && alloc=0 [ "$free" = "-" ] || [ -z "$free" ] && free=0 [ "$frag" = "-" ] || [ -z "$frag" ] && frag=0 healthy=0 [ "$health" = "ONLINE" ] && healthy=1 echo "nas_zfs_pool_size_bytes{pool=\"$name\"} $size" >> "$TMPFILE" echo "nas_zfs_pool_allocated_bytes{pool=\"$name\"} $alloc" >> "$TMPFILE" echo "nas_zfs_pool_free_bytes{pool=\"$name\"} $free" >> "$TMPFILE" echo "nas_zfs_pool_fragmentation{pool=\"$name\"} $frag" >> "$TMPFILE" echo "nas_zfs_pool_healthy{pool=\"$name\"} $healthy" >> "$TMPFILE" done mv "$TMPFILE" "$OUTFILE" chmod 644 "$OUTFILE" ''; }; }; systemd.timers.nas-zfs-pool-metrics = { description = "ZFS pool metrics timer (every 5 minutes)"; wantedBy = [ "timers.target" ]; timerConfig = { OnBootSec = "2min"; OnUnitActiveSec = "5min"; RandomizedDelaySec = "30s"; }; }; # ======================================================================== # ACL grants for backup source paths # ======================================================================== # Re-apply read access for akunito on container-owned paths so the # offsite restic pull (vps_to_nas direction) captures them even if the # source dir is recreated (e.g. container teardown + redeploy). # Idempotent — setfacl on already-correct ACL is a no-op. # See known-issues.md entry for context (LetsEncrypt cert tree was # the original gap; gone-silent rsync warnings caught it). systemd.services.nas-backup-source-acls = { description = "Apply POSIX ACLs to backup source paths (idempotent)"; after = [ "zfs-mount.service" "docker.service" ]; wantedBy = [ "multi-user.target" ]; path = [ pkgs.acl config.boot.zfs.package pkgs.coreutils ]; serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = pkgs.writeShellScript "nas-backup-source-acls" '' set -uo pipefail # Ensure POSIX ACLs are enabled on the docker dataset. # Required before setfacl will accept new entries; persisted in ZFS # property so this is also a no-op after the first run. current=$(zfs get -H -o value acltype ssdpool/docker 2>/dev/null || echo unknown) if [ "$current" != "posix" ]; then echo "Setting acltype=posixacl on ssdpool/docker (was: $current)" zfs set acltype=posixacl ssdpool/docker fi # LetsEncrypt cert tree — root:700, akunito needs read access # for the nas-backup-data rsync pull from VPS. for dir in /mnt/ssdpool/docker/compose/npm/letsencrypt; do if [ -d "$dir" ]; then setfacl -R -m u:${username}:rX "$dir" 2>&1 || true setfacl -R -d -m u:${username}:rX "$dir" 2>&1 || true echo "ACL applied: $dir" else echo "Skipping (not present): $dir" fi done ''; }; }; # ======================================================================== # NixOS update timestamp metrics (textfile collector) # ======================================================================== # Writes last system/user rebuild timestamps to a .prom file. # Same logic as prometheus-exporters.nix but decoupled from the # NixOS-native node-exporter (NAS uses Docker node-exporter). systemd.services.nas-update-metrics = { description = "Export NixOS last update timestamps for Prometheus"; after = [ "network.target" ]; path = [ pkgs.coreutils ]; serviceConfig = { Type = "oneshot"; ExecStart = pkgs.writeShellScript "nas-update-metrics" '' set -euo pipefail TEXTFILE_DIR="/var/lib/prometheus-node-exporter/textfile" HOSTNAME=$(cat /proc/sys/kernel/hostname) OUTFILE="$TEXTFILE_DIR/nixos_updates.prom" # System rebuild timestamp (current NixOS generation) SYSTEM_TS=$(stat -c %Y /nix/var/nix/profiles/system 2>/dev/null || echo 0) # Home Manager rebuild timestamp USER_TS=0 for hm_profile in /nix/var/nix/profiles/per-user/*/home-manager /home/*/.local/state/nix/profiles/home-manager; do if [ -e "$hm_profile" ]; then ts=$(stat -c %Y "$hm_profile" 2>/dev/null || echo 0) [ "$ts" -gt "$USER_TS" ] && USER_TS=$ts fi done cat > "$OUTFILE.tmp" <<METRICS # HELP nixos_last_update_system_timestamp Unix timestamp of last NixOS system rebuild # TYPE nixos_last_update_system_timestamp gauge nixos_last_update_system_timestamp{hostname="$HOSTNAME"} $SYSTEM_TS # HELP nixos_last_update_user_timestamp Unix timestamp of last Home Manager rebuild # TYPE nixos_last_update_user_timestamp gauge nixos_last_update_user_timestamp{hostname="$HOSTNAME"} $USER_TS METRICS mv "$OUTFILE.tmp" "$OUTFILE" ''; }; }; systemd.timers.nas-update-metrics = { description = "Export NixOS update timestamps periodically"; wantedBy = [ "timers.target" ]; timerConfig = { OnBootSec = "1min"; OnUnitActiveSec = "15min"; }; }; # ======================================================================== # Network stats textfile collector # ======================================================================== # Rootless Docker node-exporter can't see host network interfaces # (netlink and /proc/net/dev are namespace-scoped). This service reads # the real host /proc/net/dev and writes metrics for bond0/enp* interfaces. systemd.services.nas-network-metrics = { description = "Network interface metrics for Prometheus textfile collector"; after = [ "network-online.target" ]; wants = [ "network-online.target" ]; path = [ pkgs.coreutils pkgs.gawk ]; serviceConfig = { Type = "oneshot"; ExecStart = pkgs.writeShellScript "nas-network-metrics" '' set -euo pipefail OUTFILE="/var/lib/prometheus-node-exporter/textfile/network.prom" TMPFILE="$OUTFILE.tmp" cat > "$TMPFILE" << 'HEADER' # HELP nas_network_receive_bytes_total Network device receive bytes (from host /proc/net/dev) # TYPE nas_network_receive_bytes_total counter # HELP nas_network_transmit_bytes_total Network device transmit bytes (from host /proc/net/dev) # TYPE nas_network_transmit_bytes_total counter HEADER # Parse /proc/net/dev — columns: iface, rx_bytes, ..., tx_bytes (col 10) awk 'NR>2 { gsub(/:/, "", $1) iface=$1 if (iface ~ /^(bond|enp|eth)/) { printf "nas_network_receive_bytes_total{device=\"%s\"} %s\n", iface, $2 printf "nas_network_transmit_bytes_total{device=\"%s\"} %s\n", iface, $10 } }' /proc/net/dev >> "$TMPFILE" mv "$TMPFILE" "$OUTFILE" chmod 644 "$OUTFILE" ''; }; }; systemd.timers.nas-network-metrics = { description = "Network metrics timer (every 15 seconds)"; wantedBy = [ "timers.target" ]; timerConfig = { OnBootSec = "30s"; OnUnitActiveSec = "15s"; }; }; # ======================================================================== # LAN fallback interface (2.5GbE for management when bond is down) # ======================================================================== systemd.network.networks."20-lan-fallback" = { # 2026-10-22: the NIC came up as enp6s0, Name=enp10s0 matched nothing and the # leg fell to 99-ethernet-default-dhcp (UseDNS on, default metric). MAC is rename-proof. matchConfig = if (systemSettings.nasLanInterfaceMac or "") != "" then { PermanentMACAddress = systemSettings.nasLanInterfaceMac; } else { Name = systemSettings.nasLanInterface or "enp10s0"; }; networkConfig = { DHCP = "yes"; IPv6AcceptRA = true; }; dhcpV4Config = { RouteMetric = 1024; # Higher metric than bond (lower priority) UseDNS = false; # Don't override bond DNS }; }; # ======================================================================== # ZFS # ======================================================================== boot.supportedFilesystems = [ "zfs" ]; # zfsutil/nofail for EVERY zfs entry comes from the options.fileSystems submodule # below (not from nasZfsMountPoints, which only orders nas-zfs-unlock before the # known mounts). 2026-10-14: autoSystemUpdate regenerated the hardware-config while # the migration pool ssdtmp was mounted; its entries got neither flag, and the first # boot without that pool went to emergency mode (gens 88/89). # OpenZFS 2.4.x: carries the fix for the snapshot-automount race that panicked the # kernel on 2026-09-12 (openzfs/zfs#17659, PR #17943 — absent from the 2.3.x line). boot.zfs.package = pkgs.zfs_unstable; boot.zfs.extraPools = systemSettings.nasZfsPools or [ "ssdpool" "extpool" ]; # Don't prompt at boot — we auto-unlock from passphrase file on encrypted root boot.zfs.requestEncryptionCredentials = false; # Root is ext4 on LUKS: no pool is imported in stage 1, so this only pins the 26.11 default and silences the 26.05 # warning; the stage-2 zfs-import-* units follow forceImportAll (false). AINF-510. boot.zfs.forceImportRoot = false; # ARC cap (2026-10-16): unset, c_max was 61 GiB on a 62 GB box (measured), and # llama-server's prompt cache (--cache-ram) lives in an # unlimited container whose OOM would kill llama-server mid-answer. Modprobe option for # boot + a oneshot so a switch applies it live (the param is writable at runtime). boot.extraModprobeConfig = lib.mkIf ((systemSettings.nasZfsArcMaxBytes or null) != null) '' options zfs zfs_arc_max=${toString systemSettings.nasZfsArcMaxBytes} ''; systemd.services.nas-zfs-arc-max = lib.mkIf ((systemSettings.nasZfsArcMaxBytes or null) != null) { description = "Apply zfs_arc_max at runtime"; wantedBy = [ "multi-user.target" ]; after = [ "zfs-import.target" ]; restartTriggers = [ (toString systemSettings.nasZfsArcMaxBytes) ]; serviceConfig = { Type = "oneshot"; RemainAfterExit = true; }; script = "echo ${toString systemSettings.nasZfsArcMaxBytes} > /sys/module/zfs/parameters/zfs_arc_max"; }; # REQUIRED for ZFS — generate with: head -c 8 /dev/urandom | od -A none -t x1 | tr -d ' ' | head -c 8 networking.hostId = systemSettings.nasHostId or "deadbeef"; # ======================================================================== # Break systemd ordering cycle around nas-zfs-unlock + local-fs.target # ======================================================================== # NixOS 25.11 + systemd 258 introduces `systemd-bootctl.socket # After=local-fs.target` and ships `systemd-boot-random-seed.service # After=local-fs.target`. With our `nas-zfs-unlock.service # Before=local-fs.target`, the chain # local-fs.target # ← After zfs-mount.service # ← After nas-zfs-unlock.service # ← After basic.target (default dep) # ← After sockets.target # ← After {systemd-bootctl.socket | …} # ← After local-fs.target # forms a cycle. systemd breaks one edge non-deterministically per boot; # when it picks nas-zfs-unlock the keys never load, encrypted ZFS # datasets fail to mount, local-fs.target fails → emergency mode. # This is what bit gen 35 (2026-05-23) and gen 37 (2026-05-25). # VPS_PROD doesn't see this because it uses GRUB (no systemd-boot units). # # Both suppressed units are systemd-boot housekeeping, not on the boot # critical path: `bootctl` CLI still works without the socket; the # kernel still seeds entropy without the random-seed service. systemd.suppressedSystemUnits = [ "systemd-bootctl.socket" "systemd-boot-random-seed.service" ]; # ======================================================================== # ZFS pool auto-unlock after boot # ======================================================================== # The NixOS boot drive is LUKS-encrypted (passphrase at boot). # Pool passphrases are stored on the encrypted root at /etc/zfs/keys/. # This is safe because the root filesystem is only accessible after # the user enters the LUKS passphrase at boot. # # Setup (one-time, during migration): # sudo mkdir -p /etc/zfs/keys # echo -n "your-ssdpool-passphrase" | sudo tee /etc/zfs/keys/ssdpool > /dev/null # sudo chmod 000 /etc/zfs/keys && sudo chmod 400 /etc/zfs/keys/* # # Boot graph (2026-09-13 post-mortem): with default dependencies this unit sat After= # sysinit.target while being Before=local-fs.target, an ordering cycle systemd broke by # deleting a random job each boot. Deleting local-fs.target hid the fact that the fstab # ZFS mounts fail; deleting nas-zfs-unlock/zfs-mount left local-fs.target alive, the # mounts failed and OnFailure= dropped the NAS into emergency mode (gen 68 first boot). # DefaultDependencies=no takes it out of the loop, like NixOS's own zfs-import-* units. systemd.services.nas-zfs-unlock = { description = "Load ZFS encryption keys from file"; after = [ "zfs-import.target" ]; before = [ "zfs-mount.service" "local-fs.target" "shutdown.target" ] ++ nasZfsMountUnits; wantedBy = [ "zfs-mount.service" ] ++ nasZfsMountUnits; requiredBy = [ "zfs-mount.service" ]; conflicts = [ "shutdown.target" ]; unitConfig.DefaultDependencies = false; serviceConfig = { Type = "oneshot"; RemainAfterExit = true; }; script = '' KEY_DIR="/etc/zfs/keys" for pool in ${lib.concatStringsSep " " (systemSettings.nasZfsPools or [ "ssdpool" ])}; do KEY_FILE="$KEY_DIR/$pool" if [ -f "$KEY_FILE" ]; then KEYSTATUS=$(${config.boot.zfs.package}/bin/zfs get -H -o value keystatus "$pool" 2>/dev/null || echo "unknown") if [ "$KEYSTATUS" = "unavailable" ]; then echo "Unlocking $pool from $KEY_FILE..." ${config.boot.zfs.package}/bin/zfs load-key -L "file://$KEY_FILE" "$pool" && echo " $pool unlocked" || echo " $pool unlock FAILED" else echo "$pool keystatus=$KEYSTATUS (no unlock needed)" fi else echo "WARNING: No key file for $pool at $KEY_FILE" fi done ''; }; # The fstab .mount units and `zfs mount -a` race for the same datasets: whichever # loses gets "mountpoint or dataset is busy" and zfs-mount.service fails on some # boots (ssdpool/workstation_backups, 2026-10-01/02) with everything mounted fine. # `zfs mount -a` skips datasets already mounted, so run it after the fstab units. systemd.services.zfs-mount.after = nasZfsMountUnits; # ZFS auto-scrub (monthly) services.zfs.autoScrub = { enable = true; interval = "monthly"; }; # ZFS auto-snapshot (daily for media, 7-day retention) # NOTE: Datasets must have com.sun:auto-snapshot=true set for snapshots to be taken. # The nas-zfs-properties service below ensures this property is set on relevant datasets. services.zfs.autoSnapshot = { enable = systemSettings.nasAutoSnapshotEnable or false; daily = 7; weekly = 0; monthly = 0; }; # ======================================================================== # ZFS dataset property normalization (idempotent one-shot) # ======================================================================== # Ensures post-migration datasets use optimal properties: # - com.sun:auto-snapshot=true (required for zfs-auto-snapshot to work) # - dnodesize=auto (better metadata handling) # - recordsize=1M on large-file datasets (media, backups) # Runs after pool mount, idempotent (setting same value is a no-op). systemd.services.nas-zfs-properties = { description = "Normalize ZFS dataset properties"; after = [ "zfs-mount.service" ]; wantedBy = [ "multi-user.target" ]; serviceConfig = { Type = "oneshot"; RemainAfterExit = true; }; script = let pools = systemSettings.nasZfsPools or [ "ssdpool" "extpool" ]; zfs = "${config.boot.zfs.package}/bin/zfs"; in '' set -u apply() { local dataset="$1" prop="$2" want="$3" if ! ${zfs} list "$dataset" >/dev/null 2>&1; then return; fi local have have=$(${zfs} get -H -o value "$prop" "$dataset" 2>/dev/null || echo "?") if [ "$have" != "$want" ]; then echo " [set] $dataset $prop: $have -> $want" ${zfs} set "$prop=$want" "$dataset" || echo " [err] failed: $prop=$want on $dataset" fi } echo "Normalizing ZFS properties..." # Enable auto-snapshots on key datasets for ds in ${lib.concatStringsSep " " pools}; do apply "$ds" com.sun:auto-snapshot true apply "$ds" dnodesize auto done # Child datasets that need auto-snapshot for ds in ssdpool/media ssdpool/docker ssdpool/workstation_backups extpool/vps-backups; do apply "$ds" com.sun:auto-snapshot true done # Large-file datasets: recordsize=1M for sequential throughput for ds in ssdpool/media extpool/vps-backups; do apply "$ds" recordsize 1M done echo "ZFS property normalization complete." ''; }; # ======================================================================== # SMART monitoring # ======================================================================== services.smartd = { enable = true; autodetect = true; notifications = { mail = { enable = systemSettings.nasSmartMailEnable or false; recipient = systemSettings.nasSmartMailRecipient or ""; }; wall.enable = true; }; }; # ======================================================================== # NFS tuning — NFSv4 only, 16 threads # ======================================================================== # 26.05 deprecates services.nfs.server.extraNfsdConfig; services.nfs.settings renders the same [nfsd] keys into /etc/nfs.conf (the string form is ignored once settings is non-empty, so everything lives here). services.nfs.settings.nfsd = lib.mkIf (systemSettings.nfsServerEnable or false) { threads = 16; vers2 = "n"; vers3 = "n"; vers4 = "y"; "vers4.0" = "y"; "vers4.1" = "y"; "vers4.2" = "y"; }; # ======================================================================== # S3 sleep schedule — suspend at 23:00, wake at 16:00 via RTC # ======================================================================== # Set RTC alarm for next wake (runs before each suspend) systemd.services.nas-rtc-wake = { description = "Set RTC alarm to wake NAS at 16:00"; before = [ "sleep.target" ]; wantedBy = [ "sleep.target" ]; serviceConfig = { Type = "oneshot"; }; script = '' # Calculate next 16:00 timestamp TOMORROW_16=$(date -d "tomorrow 16:00" +%s) TODAY_16=$(date -d "today 16:00" +%s) NOW=$(date +%s) if [ "$NOW" -lt "$TODAY_16" ]; then WAKE_TIME=$TODAY_16 else WAKE_TIME=$TOMORROW_16 fi ${pkgs.util-linux}/bin/rtcwake -m no -t "$WAKE_TIME" echo "RTC alarm set for $(date -d @$WAKE_TIME)" # Manual suspends too (no scrape wait here: best effort; nas-suspend already waited). ${nasSleepMetric} 1 || true ''; }; # Record when the machine last came back from S3, so nas-suspend can refuse # to re-suspend a machine whose devices (ixgbe, ZFS) are still # re-initializing — doing so wedges the box on the following resume. systemd.services.nas-resume-marker = { description = "Record last resume timestamp"; after = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" ]; wantedBy = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" ]; serviceConfig.Type = "oneshot"; script = '' ${pkgs.coreutils}/bin/date +%s > /run/nas-last-resume ${nasSleepMetric} 0 || true ''; }; # Nightly suspend timer. # Persistent = false is deliberate: with Persistent = true, a manual suspend # before 23:00 means the 23:00 trigger is missed while asleep and systemd # replays it the instant the RTC wake fires — suspending <1s after resume and # corrupting device state (2026-07-14 hang). A missed nightly suspend is # harmless; the NAS simply stays awake until the next 23:00. # --- Backup read access for rootless-container-owned trees --------------- # A rootless Docker project writes its files as one of the user's subuids # (the AkuCraft Minecraft servers write level.dat, playerdata and the # skinrestorer/automodpack state as uid 100999, mode 0600). akunito owns the # user namespace but not the files, so the VPS backup puller — plain ssh as # akunito — cannot read them. rsync then copies the tree minus exactly the # files a restore needs and reports a non-fatal warning, which is how the # AkuCraft worlds spent weeks inside the offsite "configs" backup in a state # that could never have been restored (found 2026-09-18). # # A POSIX ACL fixes it without changing ownership, touching the containers or # granting anyone root: the plain entry covers what exists now, the default # entry makes every file the container creates from here on readable too. # setfacl recomputes the mask as the union of the existing entries, so the # owner's and group's own permissions are unchanged — the servers keep # writing exactly as before. acltype=posix is already set on ssdpool. # # Runs daily just after the RTC wake and well before the 18:30 pull, so a new # server directory, a restored dataset or a pool import cannot leave the # backup silently partial again. Metadata only: ~4k files take seconds. # The same mechanism was applied by hand to npm/letsencrypt long ago. systemd.services.nas-backup-acl = lib.mkIf (backupAclPaths != [ ]) { description = "Grant ${username} read access (POSIX ACL) to backup source trees"; path = [ pkgs.acl pkgs.findutils pkgs.coreutils ]; serviceConfig = { Type = "oneshot"; # root: only the owner of a file may change its ACL, and these files # belong to a subuid rather than to ${username}. User = "root"; }; script = '' for p in ${lib.escapeShellArgs backupAclPaths}; do if [ ! -d "$p" ]; then echo "nas-backup-acl: $p absent, skipping" continue fi setfacl -R -m u:${username}:rX "$p" # Default ACLs exist only on directories, so they get their own pass. find "$p" -type d -exec setfacl -m d:u:${username}:rX {} + echo "nas-backup-acl: applied to $p" done ''; }; systemd.timers.nas-backup-acl = lib.mkIf (backupAclPaths != [ ]) { description = "Timer for backup-source ACL refresh (daily 16:10 and 18:20)"; wantedBy = [ "timers.target" ]; timerConfig = { # After the 16:00 RTC wake, before the VPS pulls at 17:30/18:00/18:30 — and # again at 18:20: a Minecraft server rewrites level.dat as 0600 on every # save, which masks the inherited ACL entry, so any server run after 16:10 # left the 18:30 worlds backup with rsync code 23 (seen 2026-09-30). OnCalendar = [ "*-*-* 16:10:00" "*-*-* 18:20:00" ]; Persistent = true; RandomizedDelaySec = "2min"; }; }; systemd.timers.nas-suspend = { description = "Suspend NAS at 23:00"; wantedBy = [ "timers.target" ]; timerConfig = { OnCalendar = "*-*-* 23:00:00"; Persistent = false; }; }; systemd.services.nas-suspend = { description = "Suspend NAS to RAM"; serviceConfig.Type = "oneshot"; script = '' # Guard 1: never suspend while the machine is still settling after a # resume — that is what wedged the box on 2026-07-14. if [ -r /run/nas-last-resume ]; then RESUMED_AGO=$(( $(${pkgs.coreutils}/bin/date +%s) - $(${pkgs.coreutils}/bin/cat /run/nas-last-resume) )) if [ "$RESUMED_AGO" -lt ${toString settleSeconds} ]; then echo "Resumed ''${RESUMED_AGO}s ago (< ${toString settleSeconds}s) — refusing to suspend." exit 0 fi fi # Guard 2: only suspend inside the sleep window (23:00–16:00). Any stray # trigger outside it is a bug, not an intent to sleep. A pending retry chain # (guard 3) ends here. HOUR=$(${pkgs.coreutils}/bin/date +%H) if [ "$HOUR" -lt 23 ] && [ "$HOUR" -ge 16 ]; then echo "Outside the 23:00–16:00 sleep window (hour=$HOUR) — refusing to suspend." ${pkgs.coreutils}/bin/rm -f ${suspendPendingFile} exit 0 fi # Guard 3 (Diego 2026-10-14, after the 23:00 sleep cut a claude-nas answer): # a prompt in flight on the 3090 postpones the sleep; the pending marker makes # nas-suspend-check re-run this unit every ${toString suspendRetryMinutes} min # until the card is free (guard 2 ends the chain at 16:00). "In use" = a # request in flight, or the loaded model answered < ${toString llamaBusyGrace} s # ago (a session between two turns). Only asked while the proxy is up: a # status GET on a cold socket would start backend + docker just to answer. ${lib.optionalString llamaOn '' if ${pkgs.systemd}/bin/systemctl is-active -q llama-proxy.service; then BUSY=$(${pkgs.curl}/bin/curl -s -m 3 "http://127.0.0.1:${llamaPort}/gate/status" | ${pkgs.python3}/bin/python3 -c ' import json, sys d = json.load(sys.stdin) n = sum(d.get("inflight", {}).values()) m = d.get("loaded") idle = d.get("idle_s", {}).get(m) if m else None if n: print(f"{n} request(s) in flight on {m}") elif m and idle is not None and idle < ${toString llamaBusyGrace}: print(f"{m} answered {int(idle)} s ago") ' 2>/dev/null || true) if [ -n "$BUSY" ]; then echo "NAS 3090 busy ($BUSY) — suspend postponed ${toString suspendRetryMinutes} min." ${pkgs.coreutils}/bin/mkdir -p ${dirOf suspendPendingFile} if [ ! -e ${suspendPendingFile} ]; then # one Telegram line per night, not one per retry /run/current-system/sw/bin/infra-notify send "💤 NAS: sleep postponed — 3090 busy ($BUSY); retrying every ${toString suspendRetryMinutes} min" >/dev/null 2>&1 || true fi ${pkgs.coreutils}/bin/touch ${suspendPendingFile} exit 0 fi fi ''} # Guard 4 (2026-11-12): a Whisper subtitle batch on the 3090 (system/app/whisper-subs.nix) postpones the sleep the same way; # its unit also Conflicts=sleep.target, so a forced suspend still stops it cleanly (requests stay queued). ${lib.optionalString (systemSettings.whisperSubsEnable or false) '' # A running Type=oneshot unit is "activating", for which `is-active -q` returns 3 (verified systemd 260, Opus audit 2026-11-12). case "$(${pkgs.systemd}/bin/systemctl show -P ActiveState whisper-subs.service)" in active|activating`
   - `AINF-448`
   - `isRootless && onDemandProjects != [ ]`
   - ``docker run # --device nvidia.com/gpu=all``
   - `seq 1 30`
   - `!isRootless`
   - `systemSettings.nasZfsImportSkipUdevSettle or false`
- **system/app/nfs-userspace.nix**: Userspace NFSv3 server (unfs3) — for paths the kernel server cannot export. *Enabled when:*
   - `(systemSettings.unfs3Enable or false) && exports != [ ]`
   - `systemSettings.unfs3Interfaces or [ ]`
- **system/app/nginx-local.nix**: Nginx Local Access — Tailscale-only vhosts for *.local.akunito.com *Enabled when:* `systemSettings.nginxLocalEnable or false`
- **system/app/nix-binary-cache-client.nix**: Consume a local Nix binary cache (see system/app/nix-binary-cache.nix). *Enabled when:* `not replacing`
- **system/app/nix-binary-cache.nix**: Local Nix binary cache (harmonia) — serve DESK's /nix/store to the other machines. *Enabled when:* `cat ${pubKey}`
- **system/app/nix-build-farm.nix**: Nix build farm on VPS_PROD (AINF-505 phase 1: build-only). *Enabled when:*
   - `fail closed, the rollout stalls silently until the 54 h line`
   - `systemSettings.nixBuildFarmWeeklyEnable or false`
   - `rings != [ ]`
- **system/app/nix-build-serve.nix**: Remote Nix builder on this host for dev machines (nixBuildServeEnable). VPS_PROD: DESK/X13 send the *Enabled when:*
   - `s.nixBuildServeEnable or false`
   - `(s.nixDaemonCpuQuota or null) != null`
- **system/app/nix-extra-caches.nix**: Upstream binary caches for flake inputs that publish one (AINF-445, 2026-10-21): without *Enabled when:* `systemSettings.nixExtraCachesEnable or false`
- **system/app/nix-ld.nix**: nix-ld — run pre-built, dynamically linked Linux binaries on NixOS. *Enabled when:* `systemSettings.nixLdEnable or false`
- **system/app/nix-remote-build.nix**: Build on the VPS instead of locally while developing (nixRemoteBuildEnable). Only install.sh *Enabled when:*
   - `s.nixRemoteBuildEnable or false`
   - `extra != [ ]`
- **system/app/nolvus.nix**: Nolvus (Skyrim modlist) on NixOS — plan: docs/akunito/gaming/skyrim-nolvus-2026.md *Enabled when:* `systemSettings.nolvusEnable or false`
- **system/app/ollama-server.nix**: Local LLM inference server — Ollama, ROCm backend. *Enabled when:*
   - `cfg.ollamaServerEvictVram or false`
   - `not Requires=`
   - `evictEnable && evictTimerSec > 0`
   - `Waybar "Stop" row`
- **system/app/online-accounts.nix**: System module: online-accounts.nix
- **system/app/openclaw-matrix-bridge.nix**: OpenClaw Matrix Bridge + Fallback Monitor
- **system/app/openclaw.nix**: OpenClaw Services
- **system/app/pgbouncer.nix**: PgBouncer Connection Pooler Module *Enabled when:*
   - `moved from top-level`
   - `systemSettings.postgresqlServerEnable or false`
- **system/app/plane-bot.nix**: Plane Telegram bot (@aku_plane_bot) — runs next to Plane on VPS_PROD *Enabled when:* `bot + one Plane API token per person`
- **system/app/plane-bot/package.nix**: The plane-bot package: python daemon + shared tgcommon, unit tests in checkPhase.
- **system/app/plane-tests.nix**: Plane regression suite + `plane-deploy` (APLANE-7 / APLANE-14) — VPS_PROD only.
- **system/app/portals.nix**: XDG Desktop Portal Configuration
- **system/app/postfix-relay.nix**: Native Postfix Relay via SMTP2GO *Enabled when:* `systemSettings.postfixRelayEnable or false`
- **system/app/postgresql.nix**: PostgreSQL Server Module *Enabled when:*
   - `moved from top-level to settings`
   - `systemSettings.prometheusPostgresExporterEnable or false`
- **system/app/prometheus-blackbox.nix**: Blackbox Exporter for HTTP/HTTPS probes, ICMP ping checks, and TLS certificate monitoring *Enabled when:*
   - `systemSettings.prometheusBlackboxEnable or false`
   - `tlsTargets != [] || httpTargets != []`
- **system/app/prometheus-exporters.nix**: Prometheus Exporters Module *Enabled when:*
   - `systemSettings.prometheusExporterEnable or false`
   - `(systemSettings.prometheusExporterEnable or false) || (systemSettings.grafanaEnable or false)`
   - `systemSettings.prometheusExporterCadvisorEnable or false`
- **system/app/prometheus-host-health.nix**: Host health textfile metrics — the things node_exporter cannot see *Enabled when:* `systemSettings.rebootNoticeEnable or false`
- **system/app/prometheus-nas-backup.nix**: NAS Restic Backup Monitoring *Enabled when:* `systemSettings.prometheusNasBackupEnable or false`
- **system/app/prometheus-pfsense-backup.nix**: pfSense Full Backup + Sync + Monitoring *Enabled when:* `systemSettings.prometheusPfsenseBackupEnable or false`
- **system/app/prometheus-pfsense-pfstats.nix**: pfSense packet-filter stats → Prometheus textfile (pfsense_pf_*) *Enabled when:* `systemSettings.prometheusPfsensePfStatsEnable or false`
- **system/app/prometheus-pve-backup.nix**: Proxmox Backup Monitoring *Enabled when:* `systemSettings.prometheusPveBackupEnable or false`
- **system/app/prometheus-pve.nix**: Proxmox VE Exporter for VM/container metrics *Enabled when:* `systemSettings.prometheusPveExporterEnable or false`
- **system/app/prometheus-snmp.nix**: SNMP Exporter for pfSense and network devices *Enabled when:* `systemSettings.prometheusSnmpExporterEnable or false`
- **system/app/prometheus-workstation-exporter.nix**: Prometheus Workstation Exporter Module *Enabled when:* `(systemSettings.prometheusWorkstationExporterEnable or false) && !(systemSettings.prometheusExporterEnable or false)`
- **system/app/proton.nix**: Only applying the overlay to fix Bottles warning globally (system-wide) *Enabled when:* `userSettings.protongamesEnable == true`
- **system/app/rea-cases-mount.nix**: REA sandbox cases (AINF-408): ~/rea/cases is bind-mounted onto itself with *Enabled when:* `tmpfiles would order after # local-fs.target, which wants this mount: a cycle.`
- **system/app/reboot-ticket.nix**: reboot-ticket (AINF-637 phase 5, docs/akunito/plans/lock-rollout.md §5): "when the NAS or the VPS needs a reboot, *Enabled when:* `s.rebootTicketEnable or false`
- **system/app/redis-server.nix**: Redis Server Module *Enabled when:*
   - `allows multiple instances if needed`
   - `systemSettings.prometheusRedisExporterEnable or false`
   - `cfg.passwordFile != ""`
- **system/app/restic-backup-nas.nix**: NAS Offsite Backup — VPS pulls Docker data + configs from NAS *Enabled when:*
   - `systemSettings.nasResticBackupEnable or false`
   - `akucraftEnabled && (systemSettings.resticAkucraftPassword or "") != ""`
- **system/app/restic-backup-vps.nix**: VPS Restic Backup to TrueNAS via SFTP *Enabled when:*
   - `systemSettings.vpsResticBackupEnable or false`
   - `(systemSettings.resticDatabasesPassword or "") != ""`
   - `(systemSettings.resticServicesPassword or "") != ""`
   - `(systemSettings.resticNextcloudPassword or "") != ""`
   - `(systemSettings.resticImmichPassword or "") != ""`
- **system/app/restic-rest-server.nix**: AINF-629: restic rest-server on the NAS for workstation backups, replacing the all_squash NFS share. *Enabled when:*
   - `systemSettings.resticRestServerEnable or false`
   - `pruneRepos != [ ]`
- **system/app/samba.nix**: System module: samba.nix
- **system/app/secnews-inventory.nix**: secnews-inventory — read-only "what actually runs here" for the security news pipeline (AINF-533) *Enabled when:* `pkgs.runCommand "secnews-root-images" { } "mkdir -p $out/bin; ln -s ${rootImages} $out/bin/secnews-root-images"`
- **system/app/secnews-pipeline.nix**: secnews pipeline runner (AINF-533) — scripts/secnews/secnews.py on a timer *Enabled when:*
   - `pipeline || fallback`
   - `X13 → NAS on 2026-11-05`
   - `AINF-533`
- **system/app/shared-games.nix**: Shared game library (AINF-623): one install dir for every gaming user of the machine (group "gamers"), so a game *Enabled when:* `systemSettings.sharedGamesEnable or false`
- **system/app/shared-steam-library-tools.nix**: Steam tools for the shared Steam library (AINF-624), one definition for the Steam wrapper's guard and the reclaim
- **system/app/shared-steam-library.nix**: Shared Steam library (AINF-624): one Steam library folder in the shared game dir (AINF-623, system/app/shared-games.nix) *Enabled when:* `the gamers group and /home/games`
- **system/app/starcitizen.nix**: Kernel tweaks for Star Citizen (system-level requirement) *Enabled when:* `userSettings.starcitizenEnable == true`
- **system/app/steam.nix**: /bin/bash compatibility symlink *Enabled when:* `userSettings.steamPackEnable == true`
- **system/app/tailscale.nix**: Tailscale/Headscale Mesh VPN Service *Enabled when:*
   - `systemSettings.tailscaleEnable or false`
   - `isSubnetRouter || isExitNode`
   - `config.services.tailscale.authKeyFile != null`
   - `(systemSettings.tailscaleEnable or false) || (systemSettings.trayscaleGuiEnable or false)`
   - `systemSettings.tailscaleGuiAutostart or false`
   - `(systemSettings.tailscaleOperator or "") != ""`
   - `!lanAutoToggle`
   - `config.services.prometheus.exporters.node.enable or false`
   - `quad100-cold/-failed, home-back, mute, event`
   - `portal login, quad-100 health, missed NM events`
   - `lanAutoToggle && (systemSettings.networkManager or false)`
   - `dnsDelegates != [ ]`
- **system/app/vaultwarden-dr-push.nix**: Vaultwarden DR, VPS side (AINF-511): an age-encrypted copy of the DB + data dir to NAS_PROD, hourly while the NAS is awake. *Enabled when:* `systemSettings.vaultwardenDrPushEnable or false`
- **system/app/vaultwarden-standby.nix**: Vaultwarden DR, NAS side (AINF-511): dormant standby. Nothing starts by itself; `vault-dr-up` restores the newest *Enabled when:* `systemSettings.vaultwardenStandbyEnable or false`
- **system/app/vaultwarden.nix**: Vaultwarden — Self-hosted Bitwarden-compatible password manager *Enabled when:* `systemSettings.vaultwardenEnable or false`
- **system/app/virtualization.nix**: Virt-manager doc > https://nixos.wiki/wiki/Virt-manager *Enabled when:*
   - `userSettings.virtualizationEnable == true`
   - `!userSettings.libvirtPolkitAuth`
   - `userSettings.virtualizationEnable && userSettings.libvirtPolkitAuth`
   - `userSettings.libvirtPolkitAuth || (systemSettings.inputHardeningEnable or false)`
   - `userSettings.qemuGuestAddition == true`
- **system/app/vps-ssh-gate.nix**: vps-ssh-gate (AINF-511): what VPS_PROD may do on the NAS over ssh. Both VPS keys used to log in as the primary user with a *Enabled when:* `backupKeys != [ ] || botKeys != [ ]`
- **system/app/vram-sampler.nix**: Longitudinal VRAM sampler — what the desktop ACTUALLY peaks at, in use. *Enabled when:* `peak tracking`
- **system/app/whisper-gpu/lib.nix**: Shared 3090 take/release for the Whisper jobs (whisper-subs subtitles and any other Whisper owner).
- **system/app/whisper-subs.nix**: Whisper English subtitles on demand (NAS 3090). Plan + measurements: docs/akunito/plans/nas-whisper-subs.md. *Enabled when:* `CDI --device nvidia.com/gpu=all`
- **system/app/win11-vmctl.nix**: win11-vmctl (AINF-717): drive the win11 test guest as root with no password, and nothing else of libvirt.

### Bin

- **system/bin/aku.nix**: TODO make this work on nix-on-droid!

### Dm

- **system/dm/greetd.nix**: KWallet PAM integration for automatic wallet unlocking on login *Enabled when:*
   - `primary for graphical sessions`
   - `GTK4 greeter`
   - `30, 30, 46, 0.95`
- **system/dm/sddm-breeze-patched-theme.nix**: Copy upstream Breeze SDDM theme from Plasma Desktop
- **system/dm/sddm.nix**: KWallet PAM integration for automatic wallet unlocking on login *Enabled when:* `primary for graphical sessions`

### Hardware

- **system/hardware/amd-pmc-smi-quirk.nix**: Rebuilds only amd_pmc with one more entry in fwbug_list, instead of the kernel (boot.kernelPatches). *Enabled when:* `product != null`
- **system/hardware/amdgpu-stack-pin.nix**: AMD GPU driver stack (AINF-616, flag amdgpuStackPinEnable). Kernel (amdgpu) + linux-firmware come from ONE fixed
- **system/hardware/amdgpu-stack-pins.nix**: AMD GPU driver stack pins (AINF-616). kernel + linux-firmware: what the flake input `nixpkgs-amdgpu` (flake.nix,
- **system/hardware/amdgpu-suspend-workaround.nix**: AMD GPU suspend/resume workarounds. Three INDEPENDENT mitigations for three *Enabled when:* `enabled && (systemSettings.amdLACTdriverEnable or false)`
- **system/hardware/bluetooth.nix**: bluetoothBlockDuringSleep (AINF-482, LAPTOP_YOGA Intel 8265 8087:0a2b, measured 2026-12-07 over 20 resumes): *Enabled when:*
   - `systemSettings.bluetoothDisableUsbAutosuspend or false`
   - `systemSettings.bluetoothBlockDuringSleep or false`
- **system/hardware/devbox.nix**: devbox — an unattended development/test box driven over SSH (winsub on DESK_A_DEV). *Enabled when:*
   - `user != null`
   - `espUuid != null`
   - `espUuid != null && (systemSettings.devBoxBootOrderFirst or false)`
- **system/hardware/drives.nix**: drivePermFixups (AINF-715): one root oneshot per mount, bound to its mount unit, so a nofail mount that fails *Enabled when:*
   - `systemSettings.disk1_enabled`
   - `systemSettings.disk2_enabled`
   - `systemSettings.disk3_enabled`
   - `systemSettings.disk4_enabled`
   - `systemSettings.disk5_enabled`
   - `systemSettings.disk6_enabled`
   - `systemSettings.disk7_enabled`
   - `systemSettings.disk8_enabled`
   - `systemSettings.disk9_enabled`
- **system/hardware/fingerprint.nix**: Fingerprint reader support (fprintd)
- **system/hardware/fwupd.nix**: fwupd / LVFS firmware updates. *Enabled when:* `systemSettings.fwupdEnable or false`
- **system/hardware/gpu-mem-sampler.nix**: Periodic VRAM / GTT / MemAvailable sampler for AMD GPUs.
- **system/hardware/gpu-monitoring.nix**: GPU Monitoring Packages based on GPU type *Enabled when:*
   - `systemSettings.gpuType == "amd"`
   - `systemSettings.gpuType == "intel"`
   - `systemSettings.gpuType == "nvidia"`
   - `!(lib.elem systemSettings.gpuType [ "amd" "intel" "nvidia" ])`
- **system/hardware/greeter-lid-suspend.nix**: Suspend when the lid stays closed at the login screen (no user session). *Enabled when:* `systemSettings.greeterLidSuspendEnable or false`
- **system/hardware/hibernate.nix**: Hibernation support for laptops with LUKS-encrypted swap *Enabled when:*
   - `(systemSettings.hibernateEnable or false) && (systemSettings.hibernateSwapLuksUUID or null) != null`
   - `!(systemSettings.hibernatePowerKeyToLogind or false)`
- **system/hardware/inhibit-auto-suspend.nix**: Prevent AUTOMATIC (idle) system suspend on always-on desktops. *Enabled when:* `systemSettings.autoSuspendInhibit or false`
- **system/hardware/initrd-ssh-unlock.nix**: LUKS unlock over SSH in the systemd initrd, LAN only (AINF-514; design + Opus audits 2026-10-25/26). *Enabled when:* `lib.mkMerge [ { assertions = [ { assertion = s.initrdSystemdEnable or false; message = "initrdSshUnlockEnable needs initrdSystemdEnable (systemd stage 1)"; } { assertion = (s.initrdSshUnlockAuthorizedKeys or [ ]) != [ ]; message = "initrdSshUnlockAuthorizedKeys is empty"; } { assertion = (s.initrdSshUnlockMac or "") != "" && addr != null; message = "initrdSshUnlockMac and initrdSshUnlockAddress must be set"; } ]; boot.initrd.availableKernelModules = s.initrdSshUnlockKernelModules or [ ]; boot.initrd.systemd.network.enable = true; boot.initrd.network.ssh = { enable = true; port = s.initrdSshUnlockPort or 2222; hostKeys = [ (if (s.initrdSshUnlockHostKey or null) != null then s.initrdSshUnlockHostKey else "/etc/secrets/initrd/ssh_host_ed25519_key") ]; authorizedKeys = s.initrdSshUnlockAuthorizedKeys or [ ]; extraConfig = '' MaxAuthTries 2 LoginGraceTime 30 MaxStartups 3:50:10 PerSourceMaxStartups 2 ''; }; boot.initrd.systemd.users.root.shell = "/bin/systemd-tty-ask-password-agent"; boot.initrd.systemd.network.networks."10-initrd-unlock" = net { PermanentMACAddress = s.initrdSshUnlockMac; } addr; boot.initrd.systemd.storePaths = [ "${pkgs.iproute2}/bin/ip" ]; boot.initrd.systemd.services.initrd-unlock-net-flush = { description = "Remove the initrd SSH-unlock address before switch-root"; wantedBy = [ "initrd-switch-root.target" ]; before = [ "initrd-switch-root.service" ]; after = [ "initrd-fs.target" ]; unitConfig.DefaultDependencies = false; serviceConfig = { Type = "oneshot"; ExecStart = [ "-${pkgs.iproute2}/bin/ip -4 route flush metric 2048" "-${pkgs.iproute2}/bin/ip -4 address flush to ${addr}" ] ++ map (a: "-${pkgs.iproute2}/bin/ip -4 address flush to ${a}") extraAddrs; }; }; } (lib.mkIf (!config.systemd.network.enable) { # The initrd networkd leaves /run/systemd/netif/state behind (carrier, ADDRESS_STATE=off once the flush above # ran). Without networkd in stage 2 (NetworkManager hosts) nothing rewrites it, and timesyncd reads it as offline # for the whole boot: DESK 2026-11-24, no NTP since boot 8 days earlier, clock 11 s fast (AINF-592). With the # directory gone timesyncd treats the network as online (no networkd data = online). systemd.services.initrd-netif-state-drop = { description = "Drop the initrd networkd state so timesyncd sees the network"; wantedBy = [ "sysinit.target" ]; before = [ "sysinit.target" "systemd-timesyncd.service" ]; unitConfig.DefaultDependencies = false; # RemainAfterExit: without it every transaction that pulls sysinit.target re-ran it; DESK 2026-12-01 boot: 5 starts # in 4 s, then start-limit-hit and 2 "Failed to start" errors (harmless, the first run had already worked). serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = "${pkgs.coreutils}/bin/rm -rf /run/systemd/netif"; }; }; }) (lib.mkIf (extraAddrs != [ ]) { # flush only after networkd (and wpa_supplicant) are gone, or networkd may re-add the address boot.initrd.systemd.services.initrd-unlock-net-flush.after = [ "systemd-networkd.service" ] ++ lib.optional wifi "initrd-unlock-wifi.service"; }) { boot.initrd.availableKernelModules = lib.concatMap (l: l.kernelModules or [ ]) extra; boot.initrd.systemd.network.networks = lib.listToAttrs (lib.imap1 (i: l: { name = "1${toString i}-initrd-unlock-wired"; value = netAcd (l.match or { PermanentMACAddress = l.mac; }) l.address; # match = { Driver = "r8152"; } survives a dock MAC pass-through change }) extra); } (lib.mkIf wifi { assertions = [ { assertion = wIf != "" && (s.initrdSshUnlockWifiMac or "") != "" && wAddr != null; message = "initrdSshUnlockWifiInterface, initrdSshUnlockWifiMac and initrdSshUnlockWifiAddress must be set"; } ]; # ccm/ctr (CCMP), cmac (PMF/BIP): mac80211 request_module()s them at key install; not in the initrd otherwise # (measured). No gcm: GCMP would also need ghash-generic, and the home AP is CCMP. boot.initrd.availableKernelModules = (s.initrdSshUnlockWifiKernelModules or [ ]) ++ [ "ccm" "ctr" "cmac" ]; # wireless-regdb (regulatory.db + .p7s) arrives through hardware.firmware: cfg80211 lists it as MODULE_FIRMWARE boot.initrd.systemd.network.networks."19-initrd-unlock-wifi" = netAcd { PermanentMACAddress = s.initrdSshUnlockWifiMac; } wAddr; # appended to the initrd on the ESP at bootloader install, like the host key; must exist before the deploy boot.initrd.secrets."/etc/wpa_supplicant-initrd.conf" = wConf; boot.initrd.systemd.storePaths = [ "${wpa}/bin/wpa_supplicant" ]; boot.initrd.systemd.services.initrd-unlock-wifi = { description = "Wi-Fi association for the initrd SSH unlock"; # pulled in by the netdev, NOT by initrd.target: a target waits for its Wants= (implicit After=), so a missing # wlp3s0 would hold switch-root for the 90 s device timeout after the passphrase wantedBy = [ wDev ]; bindsTo = [ wDev ]; after = [ wDev "initrd-nixos-copy-secrets.service" ]; wants = [ "initrd-nixos-copy-secrets.service" ]; # stopped (deauth) before switch-root; NetworkManager starts its own wpa_supplicant in stage 2 conflicts = [ "initrd-switch-root.target" "shutdown.target" ]; before = [ "initrd-switch-root.target" "shutdown.target" ]; unitConfig = { DefaultDependencies = false; ConditionPathExists = "/etc/wpa_supplicant-initrd.conf"; }; serviceConfig = { ExecStart = "${wpa}/bin/wpa_supplicant -D nl80211 -i ${wIf} -c /etc/wpa_supplicant-initrd.conf"; Restart = "on-failure"; RestartSec = 5; TimeoutStopSec = 5; }; }; }) ]`
- **system/hardware/input-hardening.nix**: AINF-708: no user process may read the keyboards' raw evdev/hidraw/usbfs nodes. The profile drops "input" from the user's groups
- **system/hardware/io-scheduler.nix**: Consolidated I/O scheduler optimization for all profile types *Enabled when:*
   - `better than none for modern NVMe`
   - `same as desktop - good for interactive workloads`
   - `systemSettings.profile == "homelab"`
- **system/hardware/joycond.nix**: Enable joycond daemon: combines Joy-Con pairs into a single virtual gamepad
- **system/hardware/kernel-pins.nix**: AINF-405: pin the kernel series and fail the build when the NVIDIA driver or the *Enabled when:*
   - `series != null`
   - `nvSeries != null && isNvidia`
   - `zfsSeries != null && zfsOn`
- **system/hardware/kernel.nix**: Kernel 7.2 split the AMD 800-series chipset xHCI (1022:43fc/43fd, "Promontory 21") *Enabled when:*
   - `!(systemSettings.amdgpuStackPinEnable or false)`
   - `systemSettings.initrdLuksKeyFile or null != null`
   - `systemSettings.initrdSystemdEnable or false`
   - `systemSettings.initrdLuksPrimary or null != null`
- **system/hardware/keychron.nix**: Keychron keyboards (vendor 3434) on hidraw for the Keychron Launcher / VIA over WebHID.
- **system/hardware/laptop-power-tuning.nix**: Laptop power tuning — idle power reduction
- **system/hardware/lid-wake-resleep.nix**: Lid open when sleep started + closed after the wake = the wake came from closing the lid: sleep again. *Enabled when:* `systemSettings.lidWakeResleepEnable or false`
- **system/hardware/maintenance-resume-guard.nix**: Heavy maintenance waits for a quiet desktop after resume/boot (AINF-548). Flag maintenanceResumeGuardEnable. *Enabled when:*
   - `audit 2026-11-16, # not measured`
   - `userSettings.dockerEnable or false`
   - `userSettings.dockerRootlessEnable or false`
   - `userSettings.userNixGcEnable or false`
   - `systemSettings.claudeBackupToNextcloudEnable or false`
- **system/hardware/network-bonding.nix**: Network bonding (LACP link aggregation) module *Enabled when:*
   - `bondingEnabled && interfaces != []`
   - `mode == "802.3ad"`
   - `lib.listToAttrs (map (iface: { name = iface; value = { useDHCP = false; }; }) interfaces) // { # Configure bond0 IP addressing bond0 = if useDhcp then { useDHCP = true; } else if staticIp != null then { useDHCP = false; ipv4.addresses = [{ address = lib.head (lib.splitString "/" staticIp.address); prefixLength = lib.toInt (lib.last (lib.splitString "/" staticIp.address)); }]; } else { useDHCP = true; # Fallback to DHCP }; }`
   - `useNetworkd && staticIp != null && !useDhcp`
   - `{ "NetworkManager/system-connections/bond0.nmconnection" = { text = nmBondConnection; mode = "0600"; }; } // lib.listToAttrs (map (iface: { name = "NetworkManager/system-connections/bond0-slave-${iface}.nmconnection"; value = { text = nmSlaveConnection iface; mode = "0600"; }; }) interfaces) // lib.listToAttrs (map (vlan: { name = "NetworkManager/system-connections/bond0-vlan${toString vlan.id}.nmconnection"; value = { text = nmVlanConnection vlan; mode = "0600"; }; }) vlans)`
   - `lib.stringAfter [ "etc" ] '' if ${pkgs.systemd}/bin/systemctl is-active --quiet NetworkManager; then ${pkgs.networkmanager}/bin/nmcli connection reload || true fi ''`
   - `ringBufferSize != null`
   - `priority 100`
- **system/hardware/nfs_client.nix**: `reap`: drop what is dead, restore what this script parked and is back. *Enabled when:*
   - `systemSettings.nfsClientEnable == true`
   - `(systemSettings.nfsClientEnable == true) && (systemSettings.networkManager or false)`
- **system/hardware/nfs_server.nix**: NFS *Enabled when:*
   - `systemSettings.nfsServerEnable == true`
   - `systemSettings.nfsServerEnable == true && shareAcls != [ ]`
- **system/hardware/nouveau-blacklist.nix**: A dGPU with no driver configured: keep nouveau off it. Unbound, the card stays in
- **system/hardware/nvidia.nix**: Headless NVIDIA compute (CUDA in containers), no X, no display on the card. *Enabled when:*
   - `(s.gpuType or "none") == "nvidia"`
   - `the NAS's docker-stop units # included`
   - `powerLimit != null`
   - `docker 25+`
   - `ctk && rootless`
   - `s.nvidiaGpuExporterEnable or false`
- **system/hardware/opengl.nix**: Unstable's Mesa recipe evaluated with THIS package set (callPackage from *Enabled when:*
   - `mesaUnstableRecipe pkgs`
   - `mesaUnstableRecipe pkgs.pkgsi686Linux`
   - `systemSettings.gpuType == "amd"`
   - `systemSettings.amdLACTdriverEnable == true`
- **system/hardware/performance.nix**: Consolidated performance optimizations for all profile types *Enabled when:*
   - `desktop-optimized`
   - `battery-focused`
   - `systemSettings.nixDaemonBackgroundEnable or false`
   - `systemSettings.profile == "homelab"`
- **system/hardware/power.nix**: Overriding to disable power-profiles-daemon *Enabled when:*
   - `systemSettings.TLP_ENABLE == true`
   - `systemSettings.LOGIND_ENABLE == true`
   - `systemSettings.iwlwifiDisablePowerSave == true`
- **system/hardware/printing.nix**: https://nixos.wiki/wiki/Printing *Enabled when:*
   - `systemSettings.serviceScannerEnable == true`
   - `systemSettings.servicePrinting == true`
   - `systemSettings.networkPrinters == true`
   - `systemSettings.sharePrinter == true`
- **system/hardware/resource-limits.nix**: Resource guards for a machine where one runaway process must not take the host or the *Enabled when:*
   - `s.resourceLimitsEnable or false`
   - `(s.nixMaxJobs or null) != null`
   - `(s.nixBuildCores or null) != null`
- **system/hardware/rgb-off.nix**: One-shot OpenRGB call re-run at boot, after every resume and on hotplug of rgbOffUsbDevices: the MSI *Enabled when:*
   - `args != [ ] || usbDevices != [ ]`
   - `usbIds != [ ]`
- **system/hardware/rpi-debug-probe.nix**: Raspberry Pi Debug Probe (CMSIS-DAP, 2e8a:000c): give the seat user an ACL on its raw USB node so OpenOCD
- **system/hardware/suspend-debug.nix**: Suspend/resume debug instrumentation *Enabled when:* `systemSettings.suspendDebugEnable or false`
- **system/hardware/systemd.nix**: Journald limits - prevent disk thrashing and limit log size *Enabled when:*
   - `systemSettings.coredumpMaxUse != null`
   - `systemSettings.coredumpStorageNone or false`
- **system/hardware/thinkpad.nix**: Lenovo Thinkpad hardware optimizations via nixos-hardware *Enabled when:*
   - `systemSettings.thinkpadEnable && (systemSettings.thinkpadConvertible or false)`
   - `set above`
   - `systemSettings.thinkpadEnable && (systemSettings.thinkfanEnable or false)`
- **system/hardware/thunderbolt.nix**: Thunderbolt support: bolt daemon, auto-authorization, and diagnostic tools *Enabled when:* `systemSettings.thunderboltEnable or false`
- **system/hardware/time.nix**: System module: time.nix
- **system/hardware/tmp-hygiene.nix**: /tmp hygiene for hosts whose /tmp lives on the root disk (not tmpfs). AINF-436.
- **system/hardware/usb-port-disable.nix**: Disables the USB port of each listed device ("vvvv:pppp") as soon as it enumerates: the device is *Enabled when:* `ids != [ ]`
- **system/hardware/usb-wake-guard.nix**: usb-wake-guard — keep chosen USB devices from waking the machine, and log what woke it.
- **system/hardware/webcam-controls.nix**: Persist v4l2 webcam controls (brightness/contrast/gain/etc.) across reboot,
- **system/hardware/wol.nix**: Wake-on-LAN persistence module *Enabled when:*
   - `a`
   - `lib.stringAfter [ "etc" ] '' if ${pkgs.systemd}/bin/systemctl is-active --quiet NetworkManager; then ${pkgs.networkmanager}/bin/nmcli connection reload || true fi ''`
   - `staticIp != ""`
- **system/hardware/xbox.nix**: NOTE you might need to add xpad as Kernel Module on your flake.nix
- **system/hardware/xhci-watchdog.nix**: xhci-watchdog — rebind an xHCI controller the kernel declared dead.
- **system/hardware/zram.nix**: Compressed swap in RAM ahead of the disk swap (AINF-443, 2026-10-22).
- **system/hardware/zswap.nix**: zswap: compressed RAM cache in front of the disk swap (AINF-548). Flag zswapEnable.

### Hardware-Configuration.Nix

- **system/hardware-configuration.nix**: Do not modify this file!  It was generated by ‘nixos-generate-config’

### Packages

- **system/packages/system-basic-tools.nix**: === Basic CLI Tools === *Enabled when:* `systemSettings.systemBasicToolsEnable or true`
- **system/packages/system-network-tools.nix**: === Networking Tools (Advanced) === *Enabled when:* `systemSettings.systemNetworkToolsEnable or false`
- **system/packages/yt-dlp.nix**: Imported for every NixOS profile by lib/flake-base.nix. Unstable on purpose: *Enabled when:* `systemSettings.ytDlpEnable or true`

### Security

- **system/security/acme.nix**: ACME Certificate Management (Let's Encrypt) *Enabled when:*
   - `systemSettings.acmeEnable or false`
   - `systemSettings.acmeCopyToSharedCerts or true`
- **system/security/agent-sudo.nix**: agent-sudo (AINF-717): the root steps Claude runs on DESK without Diego's password, until Claude has a uid of its own
- **system/security/auto-deploy.nix**: autoSystemDeploy — a node deploys origin/main on its own once the build farm has built it *Enabled when:*
   - `systemSettings.notificationOnFailureEnable or false`
   - `got ${lockGate}`
   - `recheckAfter != null`
   - `retry != null`
- **system/security/automount.nix**: devmon is a user unit (WantedBy=default.target), so the sddm greeter's user manager (uid 175)
- **system/security/autoupgrade.nix**: ====================== Auto System Update ====================== *Enabled when:*
   - `systemSettings.autoSystemUpdateEnable == true`
   - `systemSettings.notificationOnFailureEnable or false`
   - `systemSettings.autoSystemUpdateEnable == true && (systemSettings.autoSystemUpdateRetryEvery or null) != null`
   - `systemSettings.autoUserUpdateEnable == true`
- **system/security/blocklist.nix**: networking.extraHosts = ''
- **system/security/docker-firewall.nix**: Close the Docker firewall bypass. *Enabled when:* `e.g. [ \"bond0\" \"eno1\" \"tailscale0\" ]`
- **system/security/egress-audit.nix**: Egress Monitoring — Daily Outbound Connection Audit (SEC-AUDIT-04) *Enabled when:* `systemSettings.egressAuditEnable or false`
- **system/security/fail2ban.nix**: Dynamic home WAN IP (Orange PL changes it, a hard-coded /32 went stale 2026-10-24 and then covered a stranger):
- **system/security/firejail.nix**: prismlauncher = {
- **system/security/firewall.nix**: nixos-fw-rpfilter (mangle) is rebuilt on every reload before extraCommands run (NixOS *Enabled when:*
   - `systemSettings.firewallLogRefusedEnable or false`
   - `rpExempt != [ ]`
- **system/security/firewallBasic.nix**: Firewall
- **system/security/fscrypt-home-lib.nix**: AINF-628: imported by fscrypt-home.nix (which also adds the ExecConditions to home_backup_<user> and
- **system/security/fscrypt-home.nix**: AINF-628 phase A: fscrypt v2 homes unlocked by the login password (pam_fscrypt), locked by a root unit once the *Enabled when:*
   - `allEnc != [ ]`
   - `next, optional`
   - `encUsers != [ ]`
   - `sshUnlock != [ ]`
- **system/security/gitea-client.nix**: Fleet-side trust for the dotfiles origin on Gitea (AINF-505 phase 0, 2026-10-24). *Enabled when:* `systemSettings.giteaClientEnable or false`
- **system/security/gpg.nix**: Some programs need SUID wrappers, can be configured further or are *Enabled when:* `systemSettings.gpgPinentryUseWallet or false`
- **system/security/hwconfig-guard.nix**: Boot-safety guard: refuse to build a system whose fileSystems include Docker
- **system/security/nix-access-token.nix**: Nix access-tokens without leaking the PAT into the world-readable Nix store. *Enabled when:* `${asUser} timeout 20 ${nixBin} --extra-experimental-features nix-command eval --store dummy:// --impure --raw \ --expr '(import ${secretsFile}).githubAccessToken or ""' 2>/dev/null || true`
- **system/security/openvpn.nix**: System module: openvpn.nix
- **system/security/polkit.nix**: System module: polkit.nix
- **system/security/rare-net-protocols.nix**: AINF-709: kernel modules for rare socket families and protocols that nothing on the machine uses, kept from loading
- **system/security/restic.nix**: A stamp exists in laptop mode (guard) and whenever the age metric reads it. *Enabled when:*
   - `systemSettings.homeBackupEnable == true`
   - `systemSettings.resticWrapper == true`
   - `systemSettings.homeBackupCallNextEnabled or false`
   - `systemSettings.homeBackupEnable == true && (systemSettings.homeBackupRetryEvery or null) != null`
   - `systemSettings.remoteBackupEnable == true`
   - `systemSettings.backupMonitoringEnable or false`
   - `systemSettings.homeBackupEnable == true && ageMetric`
   - `!(systemSettings.homeBackupEnable == true && ageMetric) && ((systemSettings.prometheusWorkstationExporterEnable or false) || (systemSettings.prometheusExporterEnable or false))`
- **system/security/secret-files.nix**: Secret files rendered OUTSIDE the Nix store (AINF-503, 2026-10-23).
- **system/security/ssh-agent-windows.nix**: sshAgentWindowsBridge (NixOS-WSL only): SSH_AUTH_SOCK -> the Windows OpenSSH *Enabled when:* `npiperelay`
- **system/security/sshd.nix**: extraLoginUsers.*.sshKeys (AINF-714): key-only ssh login for that account (AllowUsers; the keys go to
- **system/security/store-source-sweep.nix**: Sweep decrypted copies of this repo out of /nix/store (AINF-505 / AINF-503, 2026-10-24). *Enabled when:* `(found + 1)`
- **system/security/sudo.nix**: A key without its comment. *Enabled when:*
   - `systemSettings.sudoNOPASSWD == true`
   - `or when it dies there`
   - `agentSudo && sudoKeys != null`
   - `systemSettings.sudoAskpassEnable or false`
   - `systemSettings.wrappSudoToDoas == true`
- **system/security/update-failure-notification.nix**: Email notification service for auto-update failures *Enabled when:*
   - `systemSettings.notificationOnFailureEnable or false`
   - `can be instantiated for different services`
- **system/security/wifi-audit.nix**: WiFi Security Audit Toolkit *Enabled when:* `CLI`
- **system/security/wireguard-server.nix**: WireGuard Server — Point-to-Point Backup Tunnel (VPS <-> pfSense) *Enabled when:*
   - `systemSettings.wireguardServerEnable or false`
   - `!(systemSettings.wireguardServerTrustInterface or true)`
   - `systemSettings.wireguardServerEgressFilter or false`
   - `systemSettings.wireguardServerMetricsEnable or false`

### Shell

- **system/shell/env-profile.nix**: Environment Profile Variable Module (NixOS)

### Style

- **system/style/stylix.nix**: CRITICAL: Use "JetBrainsMono Nerd Font Mono" (the Mono variant) for terminals

### Wm

- **system/wm/dbus.nix**: System module: dbus.nix
- **system/wm/fonts.nix**: Fonts are nice to have
- **system/wm/gnome-keyring.nix**: The gcr package ships its own systemd *user* units (gcr-ssh-agent.socket
- **system/wm/keyd.nix**: Keypad profiles (SWAY-18): every profile is an immutable /etc/keypad/<device>/<profile> *Enabled when:*
   - `SWAY-17`
   - `!capsPerSession`
   - `its content may have changed with this deploy`
   - `lib.mapAttrsToList (n: d: '' mkdir -p /var/lib/keypad sel=$(cat /var/lib/keypad/${n}.profile 2>/dev/null || true) if [ -z "$sel" ] || [ ! -f /etc/keypad/${n}/"$sel" ]; then sel=${defaultOf d}; fi ${pkgs.coreutils}/bin/install -D -m 0644 /etc/keypad/${n}/"$sel" /etc/keyd/${n}-active echo "$sel" > /var/lib/keypad/${n}.profile '') keypadChecked`
   - `keydCapsHyperUsers`
   - `capsDynamic && toggleUsers != [ ]`
- **system/wm/pipewire.nix**: ALSA card name -> friendly name. See systemSettings.audioDeviceRenames. *Enabled when:*
   - `AINF-712, 2026-12-14`
   - `systemSettings.pipewireX11BellDisable or false`
   - `cheap mics almost all enumerate as "USB PnP Audio Device"`
   - `mic != null`
- **system/wm/plasma6.nix**: CRITICAL: imports must be at top level, NOT inside lib.mkMerge or lib.mkIf *Enabled when:*
   - `KWallet PAM`
   - `userSettings.wm == "plasma6" || systemSettings.enableSwayForDESK == true`
   - `userSettings.wm == "plasma6" && !(systemSettings.enableSwayForDESK or false)`
   - `userSettings.wm == "plasma6"`
   - `(userSettings.wm == "plasma6" || systemSettings.enableSwayForDESK == true) && systemSettings.sddmBreezePatchedTheme`
   - `systemSettings.sddmSetupScript != null`
   - `(userSettings.wm == "plasma6" || systemSettings.enableSwayForDESK == true) && systemSettings.sddmSetupScript != null`
   - `systemSettings.hostname == "nixosaku"`
- **system/wm/sway-apps-helper.nix**: sway-apps "always connected" monitors: force a DRM connector's status so a
- **system/wm/sway.nix**: Helper: is Sway enabled (either as primary WM or as dual-WM with Plasma) *Enabled when:*
   - `patches # swayfx-unwrapped for BOTH this and Home Manager's wayland.windowManager.sway, # which is the one SDDM actually launches`
   - `swayEnabled && !(systemSettings.greetdEnable or false)`
   - `!(systemSettings.sddmBreezePatchedTheme or false)`
   - `systemSettings.sddmBreezePatchedTheme or false`
   - `(systemSettings.sddmSetupScript or null) != null`
   - `must be in systemPackages to install to /run/current-system/sw/share/sddm/themes/`
   - `if (systemSettings.sddmBreezePatchedTheme or false) then [ # Breeze-patched theme (legacy - for multi-monitor password focus fix) (import ../dm/sddm-breeze-patched-theme.nix { inherit pkgs; }) ] else if !(systemSettings.greetdEnable or false) then [ # Astronaut theme files (theme must be in BOTH systemPackages AND extraPackages) pkgs.sddm-astronaut ] else []`
   - `fixes Lutris "Found no drivers" error`
   - `swayEnabled && systemSettings.gpuType == "amd"`
   - `Sway-specific`
   - `English/Spanish`
   - `AltGr Dead Keys`
- **system/wm/wayland.nix**: environment.systemPackages = with pkgs;
- **system/wm/x11.nix**: Configure X11
- **system/wm/xmonad.nix**: import X11 config

## User Modules

### App

- **user/app/ai/aichat.nix**: Aichat Module
- **user/app/browser/brave.nix**: Module installing brave as default browser
- **user/app/browser/floorp.nix**: Module installing  as default browser
- **user/app/browser/librewolf.nix**: Module installing librewolf as default browser
- **user/app/browser/qute-containers.nix**: User module: qute-containers.nix
- **user/app/browser/qutebrowser.nix**: bindings from doom emacs
- **user/app/browser/vivaldi.nix**: Wrapper for Vivaldi to force KWallet 6 password store *Enabled when:* `userSettings.flatpakEnable or true`
- **user/app/browser/zen.nix**: Zen Browser (Firefox fork), installed ALONGSIDE the default browser module and *Enabled when:*
   - `userSettings.zenTabDiscardEnable or false`
   - `userSettings.spotifyUrlHandlerEnable or false`
   - `{ "text/html" = "zen-beta.desktop"; "x-scheme-handler/http" = "zen-beta.desktop"; "x-scheme-handler/https" = "zen-beta.desktop"; "x-scheme-handler/about" = "zen-beta.desktop"; "x-scheme-handler/unknown" = "zen-beta.desktop"; } // lib.optionalAttrs (userSettings.spotifyUrlHandlerEnable or false) { "x-scheme-handler/spotify" = "spotify.desktop"; }`
   - `lib.hm.dag.entryAfter [ "writeBoundary" ] '' stale="$HOME/.local/share/applications/zen-beta.desktop" if [ -f "$stale" ] && [ ! -L "$stale" ]; then echo "Removing stale $stale (shadows managed desktop entry)" rm "$stale" fi ''`
   - `enable/disable, preferences`
   - `${lib.getExe pkgs.jq} --arg id "${modId}" ' def to_local: if (. // "" | test("^https?://")) then (split("/") | last) else . end; .id = $id | .enabled = true | .origin = "store" | ."no-updates" = true | .style = ( if (.style | type) == "string" then { "chrome": (.style | to_local), "content": "" } elif (.style | type) == "object" then { "chrome": ((.style.chrome // "") | to_local), "content": ((.style.content // "") | to_local) } else { "chrome": "", "content": "" } end ) | if .preferences then .preferences = (.preferences | to_local) else . end | if .readme then .readme = (.readme | to_local) else . end ' "${webPanelsMod}/theme.json"`
- **user/app/calendar/calendar.nix**: Typelibs needed by gi.require_version() inside eds-refresh.py. *Enabled when:* `sign in`
- **user/app/claude-code/claude-browser.nix**: brave-claude (AINF-646): a Brave profile of its own that Claude drives over CDP through the `brave` MCP server *Enabled when:* `ws != null`
- **user/app/claude-code/claude-code.nix**: Standalone mode: claudeCodeEnable without full developmentToolsEnable (for VPS/headless) *Enabled when:*
   - `for npx/MCP`
   - `"file changed as we # read it", lock files removed mid-read`
- **user/app/claude-code/claude-sync-pkg.nix**: claude-sync package builder — shared by claude-code.nix (hooks need the
- **user/app/claude-code/claude-sync.nix**: claude-sync — Home Manager side: package, `claude` wrapper, 15-minute timer. *Enabled when:* `Claude killed, hand-edited skill, # machine rebooted mid-session`
- **user/app/claude-code/local-backend.nix**: Commands on the NAS 3090 llama-server (router mode, presets = aiPresets names): *Enabled when:* `url != ""`
- **user/app/claude-code/mcp-env-vars.nix**: MCP credentials for Claude Code (AINF-504). Pure function of systemSettings, used by
- **user/app/claude-code/mcp-launcher.nix**: `claude-mcp <server>`: how every .mcp.json server starts (AINF-504 phase 2, 2026-11-13). It reads
- **user/app/claude-code/projects-workspace.nix**: ~/Projects as a single Claude Code workspace for several projects.
- **user/app/daneel/daneel.nix**: Daneel: what the Claude sessions of every machine are doing, in the tmux bar and in a panel (`prefix g`). Plan: docs/akunito/plans/tmux-fleet/ (AINF-663).
- **user/app/database/db-credentials.nix**: Database Credentials Module *Enabled when:* `the attribute NAME`
- **user/app/development/development.nix**: Development tools and IDEs
- **user/app/development/dotnet.nix**: .NET toolchain for AkuWM (github.com/akunito/AkuWM), built from WSL on DESK_W11. *Enabled when:* `systemSettings.dotnetDevEnable or false`
- **user/app/dmenu-scripts/networkmanager-dmenu.nix**: gui_if_available = <True or False> (Default: True)
- **user/app/doom-emacs/doom.nix**: This block from https://github.com/znewman01/dotfiles/blob/be9f3a24c517a4ff345f213bf1cf7633713c9278/emacs/default.nix#L12-L34
- **user/app/file-manager/file-manager.nix**: File manager configuration module
- **user/app/flatpak/flatpak.nix**: services.flatpak.enable = true;
- **user/app/games/games-heavy.nix**: gamingStackPinEnable (AINF-615): UMU_RUNTIME_UPDATE=0 keeps the runtime gaming-stack-pinned.nix installs; without *Enabled when:* `userSettings.protongamesEnable or false`
- **user/app/games/games-light.nix**: Handheld consoles *Enabled when:*
   - `userSettings.gamesLightEnable or false`
   - `udev driver`
- **user/app/games/games.nix**: Gaming module dispatcher *Enabled when:* `gamesLightEnable`
- **user/app/games/gamesaves-sync.nix**: Game save sync (AINF-579): two-way Unison between ~/GameSaves and this user's hub on the NAS *Enabled when:* `a-z0-9_-`
- **user/app/games/gaming-pins.nix**: Gaming stack pins (AINF-615): what a game launch would otherwise download at runtime, pinned by hash. One commit
- **user/app/games/gaming-stack-pinned.nix**: Pinned gaming stack, user side (AINF-615, flag gamingStackPinEnable). Pins come from ./gaming-pins.nix; the umu *Enabled when:* `(userSettings.gamingStackPinEnable or false) && (userSettings.protongamesEnable or false)`
- **user/app/games/lutris-shared-library.nix**: Registry games (AINF-623) set up for THIS user on every HM activation: Lutris yml <slug>-shared.yml, pga.db row *Enabled when:* `games not updated for this user`
- **user/app/games/minecraft-client-mods.nix**: AkuCraft client mods — declaratively pinned to match the server
- **user/app/games/steam-shared-library.nix**: Shared Steam library, user side (AINF-624; system side + why compatdata/shadercache are per user: *Enabled when:* `shared Steam library not added for this user`
- **user/app/gaming/mangohud.nix**: MangoHud Configuration
- **user/app/gaming/vkbasalt.nix**: vkBasalt is an *opt-in* Vulkan layer: its manifest declares *Enabled when:*
   - `same philosophy as MangoHud/RADV_PERFTEST in games-heavy.nix`
   - `cas, dls, fxaa, smaa, lut`
- **user/app/git/git.nix**: https://nixos.wiki/wiki/Git
- **user/app/keepass/keepass.nix**: nixpkgs.overlays = [
- **user/app/lmstudio/lmstudio.nix**: LM Studio Module
- **user/app/nixvim/nixvim.nix**: AI "Composer" Agent: Avante with OpenRouter
- **user/app/opencode/opencode.nix**: OpenCode — terminal coding agent: DESK's local GPU (ollama, when openCodeModels is set), the NAS 3090, DeepSeek via the launchers. *Enabled when:* `lib.hasPrefix "ollama/" defaultModel`
- **user/app/ranger/ranger.nix**: Cross-platform clipboard script for ranger
- **user/app/rea/bench/bench.nix**: M1/M2 (AINF-408): the benchmark as a Nix build — same Ghidra and extension wiring as
- **user/app/rea/bench/corpus.nix**: M1 corpus (AINF-408): our own programs built with several toolchains / -O levels /
- **user/app/rea/bench/fid/distro.nix**: M2 extension (AINF-408): FID sets from the static libraries real third-party Linux
- **user/app/rea/bench/fid/fid.nix**: M2 (AINF-408): open function-ID signatures for Ghidra, generated from nixpkgs' own
- **user/app/rea/bench/fid/rust.nix**: M2 (AINF-408): Rust std FID sets from the OFFICIAL rust-std tarballs (static.rust-lang.org,
- **user/app/rea/bench/foreign-corpus.nix**: M2: binaries built with Debian/Ubuntu/Alpine toolchains (workbench/rea-bench/foreign-corpus,
- **user/app/rea/bench/kuna.nix**: M3 (AINF-408): Kuna, the Rust port of Ghidra's decompiler (Noelo-Lab/kuna, Apache-2.0),
- **user/app/rea/bench/m4/m4.nix**: M4 benchmark (AINF-408), HumanEval-Decompile style on our own functions:
- **user/app/rea/env.nix**: One tool list + environment for both REA sandboxes (AINF-408): the OCI image
- **user/app/rea/hopper.nix**: Hopper 6.4.2 Linux demo, unmodified (AINF-408 F6). REA accepts only this build: it checks
- **user/app/rea/image.nix**: REA sandbox image for tier 0 (AINF-408 F1): rootless Docker + krun. Tools and
- **user/app/rea/jeb.nix**: JEB Community Edition 5.48 (PNF Software; free, per-user; licence key inside the zip, valid
- **user/app/rea/pwndbg.nix**: pwndbg's venv without its flake's `packages`: that attrset also evaluates the portable/cross tarballs, which at the pinned commit use stdenv.isLinux/isDarwin (deprecation warnings on every HM eval, 2026-10-24). Same pkgs as its flake's pkgsBySystem (overlayDarwin is empty on Linux) → identical drv (pwndbg-env va7wkn3h…, checked 2026-10-24). Drop this file when pwndbg is bumped past the fix.
- **user/app/rea/rea-agents.nix**: rea-agents built from our fork (akunito/rea) at the upstream release commit.
- **user/app/rea/rea.nix**: REA sandbox launchers (AINF-408, plan docs/akunito/plans/rea-sandbox/). *Enabled when:* `gc-rooted in ~/.cache/rea-vm/gcroots`
- **user/app/rea/varbert/varbert.nix**: VarBERT (binsync/varbert_api 2.3.1, BSD-2; models from the authors' Dropbox, Ghidra-trained
- **user/app/rea/vm.nix**: dynamic = true: the F3b lane - the target is executed (REA capture_process_scenario) *Enabled when:*
   - `cat /mnt/ctl/proxy-port`
   - `audit 2026-10-14`
   - `Permission denied, measured`
   - `asyncio sets IPV6_V6ONLY`
   - `seq 1 60`
   - `UDP|ICMP|OTHER`
   - `measured`
   - `configparser`
   - `seq 1 300`
   - `!web`
- **user/app/rea/waydroid-images.nix**: Waydroid images (LineageOS 20 = Android 13, x86_64, no Google apps) for the --android lane
- **user/app/ssh-hosts.nix**: Shared SSH host definitions for workstations
- **user/app/swaybgplus/swaybgplus.nix**: ============================================================================ *Enabled when:* `systemSettings.swaybgPlusEnable or false`
- **user/app/swww/swww.nix**: awww doesn't exist on nixos-25.11 — pin to unstable so swww works on *Enabled when:*
   - `wallpaper backend for SwayFX`
   - `SwayFX`
   - `!waypaperTakesOver`
   - `cfgEnable && !waypaperTakesOver`
- **user/app/terminal/alacritty.nix**: Wrapper script to auto-start tmux with alacritty session *Enabled when:* `systemSettings.stylixEnable == true && (userSettings.wm != "plasma6" || (systemSettings.enableSwayForDESK or false) == true)`
- **user/app/terminal/fix-terminals.nix**: Python script to configure VS Code and Cursor terminal keybindings
- **user/app/terminal/kitty.nix**: AINF-620: Plasma homes get the theme colours from the base16 yaml (stylix does not work under Plasma 6). *Enabled when:*
   - `default shows decorations, window manager handles styling`
   - `stylixActive || plasmaThemeActive`
- **user/app/terminal/tmux.nix**: AINF-620: Plasma homes get the same status bar from the theme's base16 yaml (stylix does not work under Plasma 6). *Enabled when:*
   - `!pkgs.stdenv.hostPlatform.isDarwin`
   - `!pkgs.stdenv.hostPlatform.isDarwin && (userSettings.tmuxPersistenceEnable or false)`
- **user/app/terminal/xterm.nix**: XTerm configuration via X resources *Enabled when:* `!pkgs.stdenv.hostPlatform.isDarwin`
- **user/app/test-automation/test-automation.nix**: Test automation tools diego-notify, realme-check, test-host (AINF-703; Diego's rule 2026-12-14: tests are automated, never asked of him)
- **user/app/virtualization/virtualization.nix**: Various packages related to virtualization, compatability and sandboxing *Enabled when:* `userSettings.virtualizationEnable == true`
- **user/app/voxtype/voxtype.nix**: Voxtype - Local voice dictation for Sway *Enabled when:* `userSettings.wm == "sway"`
- **user/app/waypaper/waypaper.nix**: awww doesn't exist on nixos-25.11 — pin to unstable. *Enabled when:* `Hyper+Shift+B`
- **user/app/webpanel/webpanel.nix**: webpanel: single-page, chrome-less WebKitGTK window (userSettings.webPanelEnable).
- **user/app/wine-pins/wine-pins.nix**: Pinned Wine / GE-Proton next to the gaming Wine (games-heavy.nix), never shadowing it. *Enabled when:*
   - `userSettings.winePinsEnable or false`
   - `userSettings.winePin1Enable or false`

### Hardware

- **user/hardware/bluetooth.nix**: User module: bluetooth.nix

### Lang

- **user/lang/android/android.nix**: Android
- **user/lang/cc/cc.nix**: CC
- **user/lang/godot/godot.nix**: Gamedev
- **user/lang/haskell/haskell.nix**: Haskell
- **user/lang/python/python-packages.nix**: Python packages
- **user/lang/python/python.nix**: Python setup
- **user/lang/rust/rust.nix**: Rust setup

### Packages

- **user/packages/user-ai-pkgs.nix**: === AI & Machine Learning === *Enabled when:* `userSettings.userAiPkgsEnable or false`
- **user/packages/user-basic-pkgs.nix**: === Basic User Packages === *Enabled when:*
   - `userSettings.userBasicPkgsEnable or true`
   - `(systemSettings.nextcloudUrl or "") != ""`
- **user/packages/user-gamedev-pkgs.nix**: === Game Development === *Enabled when:* `userSettings.userGamedevPkgsEnable or false`
- **user/packages/user-media-recording.nix**: === Screen Recording & Video Production === *Enabled when:* `userSettings.userMediaRecordingEnable or false`

### Pkgs

- **user/pkgs/ranger.nix**: give image previews out of the box when building with w3m
- **user/pkgs/swaybgplus.nix**: NOTE: fetchFromGitHub hashes the *unpacked* content (like `nix store prefetch-file --unpack`).

### Shell

- **user/shell/cli-collection.nix**: Collection of useful CLI apps (cross-platform)
- **user/shell/sh.nix**: Basic aliases that don't depend on external packages *Enabled when:*
   - `AINF-609`
   - `every user-manager start`
   - `lib.hm.dag.entryAfter [ "writeBoundary" ] '' run ${pkgs.coreutils}/bin/install -d -m 0700 ${lib.escapeShellArg privateTmp} ''`
- **user/shell/starship.nix**: Write starship.toml directly with proper Unicode escapes for Nerd Font icons

### Style

- **user/style/stylix.nix**: CRITICAL: Remove trailing newline from URL and SHA256 to prevent malformed URLs *Enabled when:*
   - `userSettings.wm != "plasma6"`
   - `userSettings.wm == "plasma6" && (systemSettings.enableSwayForDESK or false) == false`
   - `userSettings.wm != "plasma6" || (systemSettings.enableSwayForDESK or false) == true`
   - `!pkgs.stdenv.hostPlatform.isDarwin && (userSettings.wm != "plasma6" || (systemSettings.enableSwayForDESK or false) == true)`

### Wm

- **user/wm/input/nihongo.nix**: Enumerate when press trigger key repeatedly
- **user/wm/picom/picom.nix**: User module: picom.nix
- **user/wm/plasma6/active-border.nix**: AINF-633: Sway-style focus border in Plasma 6 (flag plasmaActiveBorderEnable, HM only).
- **user/wm/plasma6/focus-follows-mouse.nix**: AINF-632: Sway's `focus_follows_mouse yes` in Plasma 6 (flag plasmaFocusFollowsMouseEnable, HM only).
- **user/wm/plasma6/keyd-caps-widget.nix**: AINF-610: Plasma panel widget for system/wm/keyd.nix's per-session Caps Lock (keydCapsPerSession).
- **user/wm/plasma6/plasma-dev-tools.nix**: Plasma test tooling for developing desktop changes in place (Diego's ask 2026-11-30, AINF-610 follow-up):
- **user/wm/plasma6/plasma6.nix**: home.activation = {
- **user/wm/plasma6/sway-keys.nix**: AINF-610: Sway muscle memory in Plasma 6 (flag plasmaSwayKeysEnable, HM only).
- **user/wm/sway/bt-audio-default.nix**: bt-audio-default (Diego 2026-12-07): a Bluetooth headset that connects becomes DESK's default sink and source; on *Enabled when:* `systemSettings.btAudioAutoDefaultEnable or false`
- **user/wm/sway/debug/relog-instrumentation.nix**: NDJSON sink for this repo (debug-mode compatible).
- **user/wm/sway/default.nix**: Internal cross-module wiring (kept minimal).
- **user/wm/sway/extras.nix**: The compositor package this profile actually runs. MUST match *Enabled when:*
   - `systemSettings.stylixEnable == true && (userSettings.wm != "plasma6" || systemSettings.enableSwayForDESK == true)`
   - `systemSettings.ollamaServerEnable or false`
   - `systemSettings.nasAiWidgetEnable or false`
   - `systemSettings.waybarDotfilesUpdateEnable or false`
- **user/wm/sway/kanshi.nix**: Declarative mode: Nix manages kanshi config *Enabled when:*
   - `systemSettings.swayUseSwayfx or true`
   - `declarativeMode && kanshiEnabled`
   - `imperativeMode && kanshiEnabled`
   - `imperativeMode && nativeGroups && kanshiEnabled`
- **user/wm/sway/kde-apps.nix**: KDE companion apps, Wayland-native viewers, and MIME associations for Sway session.
- **user/wm/sway/nwg-displays.nix**: User module: nwg-displays.nix
- **user/wm/sway/rofi.nix**: Theme content (Stylix or fallback)
- **user/wm/sway/session-env.nix**: Script to sync theme variables with D-Bus activation environment
- **user/wm/sway/session-systemd.nix**: AINF-441 (2026-10-21): with sway dead but sway-session.target still active, Wayland daemons *Enabled when:*
   - `systemSettings.swayncCriticalStyleEnable or false`
   - `lib.hasInfix "laptop" (lib.toLower systemSettings.hostname) || lib.hasInfix "yoga" (lib.toLower systemSettings.hostname)`
   - `systemSettings.sunshineEnable == true`
   - `systemSettings.stylixEnable == true && (systemSettings.swaybgPlusEnable or false) != true && (systemSettings.swwwEnable or false) != true && (userSettings.wm != "plasma6" || systemSettings.enableSwayForDESK == true)`
   - `systemSettings.nextcloudEnable == true`
   - `systemSettings.trayscaleGuiEnable == true`
- **user/wm/sway/startup-apps.nix**: CRITICAL: Restore qt5ct files on Sway startup to ensure correct content
- **user/wm/sway/sway-apps/default.nix**: sway-apps: window rules + manual startup apps manager (CLI now, GTK4 GUI next). *Enabled when:*
   - `settings.auto_adopt`
   - `HM's old waybar/config symlink is # gone; the apply also writes the Waybar config/CSS and the sway bar blocks, # sway_apps/waybar.py`
- **user/wm/sway/sway.nix**: User module: sway.nix
- **user/wm/sway/swayfx-config.nix**: Hyper key combination (Super+Ctrl+Alt) *Enabled when:*
   - `systemSettings.swayIdlePowerAwareEnable or false`
   - `systemSettings.swaySmartLidEnable or false`
   - `systemSettings.stylixEnable == true`
   - `Ctrl+Alt+Super`
   - `{ _type = "if"; content = ...; }`
   - `systemSettings.waypaperEnable or false`
   - `systemSettings.gamemodeEnable == true`
- **user/wm/sway/swaylock-pkg.nix**: swaylock-effects with the screencopy fix (patches/swaylock-effects-screencopy-output-removed.patch):
- **user/wm/sway/waybar.nix**: Some GPU tooling is optional depending on hardware / nixpkgs settings. *Enabled when:*
   - `!swayApps`
   - `sway-apps/default.nix`
- **user/wm/sway/xcompose.nix**: US-International dead-keys fix: make the acute dead key (') accent VOWELS only.
- **user/wm/xmonad/xmonad.nix**: User module: xmonad.nix

## Documentation

### Akunito

- **docs/akunito/README.md**: NixOS infrastructure documentation specific to akunito's environment.
- **docs/akunito/hardware.md**: Complete guide to hardware-specific configurations and optimizations.
- **docs/akunito/keybindings.md**: Complete reference for all keybindings across window managers and applications in this NixOS configuration.
- **docs/akunito/known-issues.md**: Out-of-scope bugs and stale code surfaced during other work — to fix later
- **docs/akunito/security.md**: Complete guide to security configurations and features in this NixOS setup.

### Akunito / Hardware

- **docs/akunito/hardware/android-phones-adb.md**: Reaching the Realme (USB) and Diego's Pixel 9a (wireless debugging) over adb from DESK, pairing, and Edge remote DevTools
- **docs/akunito/hardware/cpu-power-management.md**: Complete guide to CPU frequency governors and power management.
- **docs/akunito/hardware/drive-management.md**: Complete guide to managing drives, LUKS encryption, and automatic mounting.
- **docs/akunito/hardware/gpu-monitoring.md**: Complete guide to GPU monitoring tools and their configuration for different GPU types.

### Akunito / Keybindings

- **docs/akunito/keybindings/mouse-button-mapping.md**: Mouse side buttons on Sway (keyd) — Zowie FK1-DW + spare DeathAdder V3, profiles in keyd-devices.json edited in the sway-apps Keypad page; Ctrl+Alt hold and mic mute.
- **docs/akunito/keybindings/sway-bindings.md**: Generated table of every binding on DESK grouped by category — sway-apps shortcuts (editable), nix-owned sway keys, tmux binds and kitty maps. Regenerate with `sway-apps shortcuts doc --write docs/akunito/keybindings/sway-bindings.md`.
- **docs/akunito/keybindings/sway.md**: SwayFX keybindings reference, including unified rofi launcher and window overview.

### Akunito / System-Modules

- **docs/akunito/system-modules/hibernate.md**: Hibernation with LUKS-encrypted swap for laptops and desktops
- **docs/akunito/system-modules/network-bonding.md**: Network bonding (LACP link aggregation) for increased bandwidth and failover

- **docs/00_INDEX.md**: ⚠️ **AUTO-GENERATED**: Do not edit manually. Regenerate with `python3 scripts/generate_docs_index.py`
- **docs/00_ROUTER.md**: ⚠️ **AUTO-GENERATED**: Do not edit manually. Regenerate with `python3 scripts/generate_docs_index.py`
- **docs/01_CATALOG.md**: ⚠️ **AUTO-GENERATED**: Do not edit manually. Regenerate with `python3 scripts/generate_docs_index.py`
- **docs/agent-context.md**: How Claude Code loads context in this repo (rules, reference files, skills).
- **docs/daily-usage.md**: Daily aku commands, common operations, backup overview, maintenance, and script reference.
- **docs/getting-started.md**: Installation, profile selection, configuration structure, and troubleshooting for new users.
- **docs/nix-quote-escaping.md**: Guide to properly escaping quotes and special characters in Nix strings to avoid common syntax errors.
- **docs/patches.md**: Guide to understanding and using Nixpkgs patches in this configuration.
- **docs/profile-feature-flags.md**: Guide to creating and using feature flags for profile-specific module enabling. Explains the pattern of setting defaults to false and enabling features only in specific profiles.
- **docs/themes.md**: Complete guide to the theming system and available themes.

### Scripts

- **docs/scripts/README.md**: Complete reference for all shell scripts — installation, sync, update, maintenance, security, and utilities
- **docs/scripts/installation.md**: Installation and deployment scripts — install.sh, deploy.sh, set_environment.sh, flatpak-reconcile.sh
- **docs/scripts/maintenance.md**: Maintenance and automated update scripts — maintenance.sh, autoSystemUpdate.sh, autoUserUpdate.sh
- **docs/scripts/security.md**: Security scripts — cleanIPTABLESrules.sh for firewall reset; harden.sh/soften.sh retired 2026-09-22
- **docs/scripts/sync-update.md**: Synchronization and update scripts — sync.sh, sync-system.sh, sync-user.sh, update.sh, upgrade.sh, pull.sh
- **docs/scripts/utility.md**: Utility and helper scripts — fix-terminals, generate_docs_index.py, handle_docker.sh, Plasma/Sway/Ranger helpers

### Security

- **docs/security/git-crypt.md**: Git-crypt encryption for sensitive configuration data (domains, IPs, credentials)
- **docs/security/hardening.md**: Security hardening guidelines for NixOS homelab infrastructure
- **docs/security/incident-response.md**: Security incident response procedures for NixOS homelab infrastructure
- **docs/security/luks-encryption.md**: Complete guide to setting up LUKS disk encryption with SSH remote unlock capability.
- **docs/security/polkit.md**: Guide to configuring Polkit for fine-grained permission management.
- **docs/security/restic-backups.md**: Complete guide to setting up and configuring automated backups using Restic.
- **docs/security/sudo.md**: Guide to configuring sudo for remote SSH connections and specific commands.

### Setup

- **docs/setup/claude-code-setup.md**: Claude Code CLI configuration guide — security, permissions, hooks, MCP servers, and declarative sync
- **docs/setup/grafana-dashboards-alerting.md**: This guide documents how to configure Grafana dashboards and alerting for the homelab monitoring stack.
- **docs/setup/plane-integration.md**: Plane project management MCP integration for Claude Code workflows

### System-Modules

- **docs/system-modules/README.md**: Complete reference for system-level NixOS modules — app, hardware, security, WM, and utility modules
- **docs/system-modules/app-modules.md**: System application modules — Docker, Virtualization (QEMU/KVM/SPICE), Flatpak, Steam, Gamemode, Samba, AppImage
- **docs/system-modules/hardware-modules.md**: System hardware modules — drives, power, kernel, Bluetooth, printing, OpenGL, Xbox, NFS, SystemD, time
- **docs/system-modules/security-wm-utils.md**: Security, window manager, and utility modules — SSH, firewall, sudo, Polkit, Restic, WMs, keyd, aku wrapper

### User-Modules

- **docs/user-modules/README.md**: Complete reference for user-level Home Manager modules — applications, shells, window managers, theming, and packages
- **docs/user-modules/db-credentials.md**: Home Manager module for database credential files (pgpass, my.cnf, redis)
- **docs/user-modules/doom-emacs.md**: Doom Emacs user module and config layout, including Stylix theme templates and profile integration.
- **docs/user-modules/gaming.md**: Implementation details for Gaming on NixOS, covering Lutris/Bottles wrappers, Vulkan/RDNA 4 driver fixes, and Wine troubleshooting.
- **docs/user-modules/lmstudio.md**: LM Studio user module, including MCP server setup templates and web-search tooling integration guidance.
- **docs/user-modules/nixvim-beginners-guide.md**: Beginner's guide to using NixVim and Avante, including Vim navigation basics for users new to Vim/Neovim.
- **docs/user-modules/nixvim.md**: NixVim configuration module providing a Cursor IDE-like Neovim experience with AI-powered features (Avante + Supermaven), LSP intelligence, and modern editor UX.
- **docs/user-modules/ollama.md**: Ollama local LLM server configuration, RDNA4 Vulkan backend workaround, and model recommendations for RX 9070 XT.
- **docs/user-modules/picom.md**: Picom compositor module overview and where its config and Nix module live.
- **docs/user-modules/plasma6.md**: Plasma 6 configuration integration for NixOS/Home Manager with export/import and symlink-based mutability.
- **docs/user-modules/ranger-guide.md**: Ranger is a minimalistic TUI (Terminal User Interface) file manager controlled with vim keybindings, making it extremely efficient for file management tasks.
- **docs/user-modules/ranger.md**: Ranger TUI file manager module overview, keybindings, and where configuration lives in this repo.
- **docs/user-modules/rofi.md**: Rofi configuration (Stylix-templated theme, unified combi launcher, power script-mode, and grouped window overview).
- **docs/user-modules/shell-multiline-input.md**: Multi-line shell input with Shift+Enter configuration
- **docs/user-modules/stylix-containment.md**: Stylix theming containment in this repo (Sway gets Stylix; Plasma 6 does not) via env isolation + session-scoped systemd.
- **docs/user-modules/sway-apps.md**: GUI (GTK4 + libadwaita) and CLI that own two things for Sway:
- **docs/user-modules/sway-daemon-integration.md**: Sway session services are managed via systemd --user units bound to sway-session.target (official/systemd approach; no custom daemon-manager).
- **docs/user-modules/sway-output-layout-kanshi.md**: Complete Sway/SwayFX output management with kanshi (monitor config) + swaysome (workspaces), ensuring stability across reloads/rebuilds.
- **docs/user-modules/sway-to-hyprland-migration.md**: Guide to replicate SwayFX workspace and window management semantics in Hyprland using scripts and conventions.
- **docs/user-modules/swaybgplus.md**: GUI multi-monitor wallpapers for SwayFX/Wayland via SwayBG+ (Home-Manager/NixOS-safe; no Stylix/Plasma conflicts).
- **docs/user-modules/swww.md**: Robust wallpapers for SwayFX via swww (daemon + oneshot restore; rebuild/reboot safe; no polling/flicker).
- **docs/user-modules/thunderbolt-dock.md**: Thunderbolt dock setup, OWC Dock 96W, ATTO ThunderLink NS 3102 (Linux incompatible), PS/2 keyboard/touchpad fixes
- **docs/user-modules/tmux-persistent-sessions.md**: Complete guide to tmux persistent sessions with automatic save/restore across reboots using tmux-continuum and tmux-resurrect plugins
- **docs/user-modules/tmux.md**: Tmux terminal multiplexer module with custom keybindings, SSH smart launcher, and Stylix integration for modern terminal workflow.
- **docs/user-modules/unified-dark-theme-portals.md**: **ID:** `user-modules.unified-dark-theme-portals`
- **docs/user-modules/waypaper.md**: Waypaper GUI wallpaper manager — single source of truth for wallpaper restore in Sway (swww backend)
- **docs/user-modules/windows11-qxl-setup.md**: Complete guide for setting up QXL display drivers in Windows 11 VMs with SPICE for bidirectional clipboard and dynamic resolution support. Includes troubleshooting for resolution issues and driver installation.
- **docs/user-modules/wine-pins.md**: Pinned Wine and GE-Proton builds (pins 1-5) installed on DESK next to the gaming Wine without shadowing it, from the flakes akunito/wine-pins (public) and akunito/wine-pin1 (private).
- **docs/user-modules/xmonad.md**: XMonad tiling window manager module overview, auxiliary tools, and config layout in this repo.

> git-crypt encrypted docs are indexed in `docs/00_ROUTER.private.md` and `docs/01_CATALOG.private.md` (readable only in an unlocked checkout).
