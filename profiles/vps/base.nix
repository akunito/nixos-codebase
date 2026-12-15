{
  lib,
  pkgs,
  pkgs-unstable,
  systemSettings,
  userSettings,
  inputs,
  ...
}:

let
  priv = (import ../../lib/import-private.nix ./base-private.nix (_: { early = [ ]; late = [ ]; })) { inherit lib systemSettings; };
  # iptables multiport takes at most 15 ports per rule.
  ctrLoPortGroups = let
    ps = map toString (systemSettings.firewallContainerLoopbackBlockPorts or [ ]);
    go = l: if l == [ ] then [ ] else [ (lib.concatStringsSep "," (lib.take 15 l)) ] ++ go (lib.drop 15 l);
  in go ps;
in
{
  imports = [
    ../../system/shell/env-profile.nix
    ../../system/hardware/time.nix
    ../../system/security/firewall.nix
    ../../system/security/fail2ban.nix
    ../../system/security/sudo.nix
    ../../system/security/nix-access-token.nix # GitHub PAT -> 0600 per-user nix.conf (keeps it out of the world-readable store)
    ../../system/app/nix-binary-cache.nix # Local binary cache server (self-gates on nixBinaryCacheServeEnable)
    ../../system/app/nix-binary-cache-client.nix # Consume a local binary cache (self-gates on nixBinaryCacheSubstituters)
    ../../system/app/nix-build-farm.nix # Build farm for the fleet (self-gates on nixBuildFarmEnable, AINF-505)
    ../../system/app/nix-build-serve.nix # remote builder for dev machines (self-gates on nixBuildServeEnable)
    ../../system/app/secnews-inventory.nix # security news pipeline: read-only inventory + run lock (flag secnewsInventoryEnable, AINF-533)
    ../../system/app/secnews-pipeline.nix # security news pipeline runner: DESK/X13 user timer, VPS AI-free fallback (AINF-533)
    ../../system/app/headscale-node-admin.nix # infra-bot /lost + guest expiry (self-gates on headscaleNodeAdminEnable)
    ../../system/app/journal-offhost.nix # off-host journal copy (self-gates on journalUploadEnable / journalRemoteEnable)
    ../../system/security/gpg.nix
    ../../system/security/autoupgrade.nix
    ../../system/security/update-failure-notification.nix
    ../../system/security/restic.nix
    ../../system/security/polkit.nix
    ../../system/security/secret-files.nix # homelab.secretFiles → /etc/secrets rendered by install.sh, never in the store (AINF-503)
    ../../system/app/claude-mcp-env.nix # /etc/secrets/claude-mcp.env for Claude Code MCP (AINF-504)
    ../../system/security/gitea-client.nix # Gitea host keys pinned for the deploy chain (AINF-505, flag giteaClientEnable)
    ../../system/security/store-source-sweep.nix # delete decrypted repo copies from /nix/store (flag nixStoreSourceSweepEnable)
    ../../system/security/auto-deploy.nix # node deploys origin/main after the farm built it (flag autoSystemDeployEnable, AINF-505)
    ../../system/app/prometheus-exporters.nix
    ../../system/app/homelab-docker.nix
    ../../system/app/docker-rootless-maintenance.nix # GC-proof daemon ns, docker-prune, user-manager reload (self-gates on dockerRootlessEnable)
  ]
  # Rootless Docker (VPS) vs root Docker (LXC) — mutually exclusive
  ++ lib.optional (!(userSettings.dockerRootlessEnable or false)) (import ../../system/app/docker.nix {
    storageDriver = "overlay2";
    inherit pkgs pkgs-unstable userSettings lib;
  })
  # Optional service modules (same as proxmox-lxc/base.nix)
  ++ lib.optional systemSettings.mount2ndDrives ../../system/hardware/drives.nix
  ++ lib.optional (systemSettings.grafanaEnable or false) ../../system/app/grafana.nix
  ++ lib.optional (systemSettings.grafanaEnable or false) ../../system/app/alertmanager.nix # Prometheus rules -> Telegram/email (self-gates on grafanaEnable)
  ++ lib.optional (systemSettings.prometheusHostHealthEnable or false) ../../system/app/prometheus-host-health.nix # docker daemons + failed units textfile
  ++ lib.optional (systemSettings.infraNotifyEnable or false) ../../system/app/infra-notify.nix # deploy announcements to Infra Alerts (AINF-368)
  ++ lib.optional (systemSettings.amdgpuPinCheckEnable or false) ../../system/app/amdgpu-pin-check.nix # AINF-616 weekly amdgpu pin bump check -> Plane ticket
  ++ lib.optional (systemSettings.rebootTicketEnable or false) ../../system/app/reboot-ticket.nix # AINF-637 phase 5: reboot required on NAS/VPS -> Plane ticket + Telegram
  ++ priv.early # AINF-644 P2: private modules, each fragment in place (module order = definition order)
  ++ lib.optional (systemSettings.claudeSyncHubEnable or false) ../../system/app/claude-sync-hub.nix # Claude Code state sync hub (memory/sessions of DESK, X13, W11)
  ++ lib.optional ((systemSettings.docsSites or { }) != { }) ../../system/app/docs-sites.nix # baby./home.local.akunito.com: pull the private docs repos from git, build, publish (no rebuild per page)
  ++ lib.optional (systemSettings.infraBotEnable or false) ../../system/app/infra-bot.nix # Infra Alerts bot: relay + commands (AINF-368)
  ++ lib.optional (systemSettings.infraRestartEnable or false) ../../system/app/infra-restart.nix # bot's /restart target (sudoers-scoped)
  ++ lib.optional ((systemSettings.healthchecksPingUrl or "") != "") ../../system/app/healthchecks-ping.nix # dead-man's switch ping
  ++ lib.optional (systemSettings.prometheusBlackboxEnable or false) ../../system/app/prometheus-blackbox.nix
  ++ lib.optional (systemSettings.prometheusPveExporterEnable or false) ../../system/app/prometheus-pve.nix
  ++ lib.optional (systemSettings.prometheusSnmpExporterEnable or false) ../../system/app/prometheus-snmp.nix
  # prometheus-graphite removed 2026-05-14 (archived to system/app/archived/) —
  # all consumers (truenas Graphite reporter, custom ZFS exporter) retired.
  ++ lib.optional (systemSettings.prometheusPveBackupEnable or false) ../../system/app/prometheus-pve-backup.nix
  ++ lib.optional (systemSettings.prometheusPfsenseBackupEnable or false) ../../system/app/prometheus-pfsense-backup.nix
  ++ lib.optional (systemSettings.prometheusPfsensePfStatsEnable or false) ../../system/app/prometheus-pfsense-pfstats.nix
  ++ lib.optional (systemSettings.prometheusNasBackupEnable or false) ../../system/app/prometheus-nas-backup.nix
  ++ lib.optional (systemSettings.cloudflaredEnable or false) ../../system/app/cloudflared.nix
  ++ lib.optional (systemSettings.acmeEnable or false) ../../system/security/acme.nix
  ++ lib.optional (systemSettings.postgresqlServerEnable or false) ../../system/app/postgresql.nix
  ++ lib.optional (systemSettings.mariadbServerEnable or false) ../../system/app/mariadb.nix
  ++ lib.optional (systemSettings.pgBouncerEnable or false) ../../system/app/pgbouncer.nix
  ++ lib.optional (systemSettings.redisServerEnable or false) ../../system/app/redis-server.nix
  ++ lib.optional ((systemSettings.postgresqlBackupEnable or false) || (systemSettings.mariadbBackupEnable or false)) ../../system/app/database-backup.nix
  ++ lib.optional ((systemSettings.postgresqlServerEnable or false) || (systemSettings.mariadbServerEnable or false) || (systemSettings.redisServerEnable or false)) ../../system/app/database-secrets.nix
  ++ lib.optional (systemSettings.tailscaleEnable or false) ../../system/app/tailscale.nix
  ++ lib.optional (systemSettings.headscaleEnable or false) ../../system/app/headscale.nix
  ++ lib.optional (systemSettings.planeBotEnable or false) ../../system/app/plane-bot.nix # Plane Telegram bot: /status, /new, mirror sync
  ++ lib.optional (systemSettings.planeTestsEnable or false) ../../system/app/plane-tests.nix # plane-deploy: the only way Plane changes (APLANE-14)
  ++ lib.optional (systemSettings.akucraftStatusBotEnable or false) ../../system/app/akucraft-status-bot.nix
  ++ lib.optional (systemSettings.nginxLocalEnable or false) ../../system/app/nginx-local.nix
  ++ lib.optional (systemSettings.babybuddyLinkEnable or false) ../../system/app/babybuddy-link.nix
  ++ priv.late
  ++ lib.optional (systemSettings.cfAccessVerifyEnable or false) ../../system/app/cf-access-verify.nix # Access JWT re-check for nginxLocalServices.<name>.cfAccessPublic
  ++ lib.optional ((systemSettings.babybuddyDigestEnable or false) || (systemSettings.babybuddyFeedGapAlertEnable or false)) ../../system/app/babybuddy-notify.nix # AINF-578 phase 6
  ++ lib.optional (systemSettings.vaultwardenEnable or false) ../../system/app/vaultwarden.nix
  ++ lib.optional (systemSettings.vaultwardenDrPushEnable or false) ../../system/app/vaultwarden-dr-push.nix # AINF-511
  ++ lib.optional (systemSettings.giteaEnable or false) ../../system/app/gitea.nix # private git, Tailscale-only
  ++ lib.optional (systemSettings.giteaRehearsalEnable or false) ../../system/app/gitea-rehearsal.nix # AINF-638 throwaway Gitea 28 container
  ++ lib.optional (systemSettings.wireguardServerEnable or false) ../../system/security/wireguard-server.nix
  ++ lib.optional (systemSettings.egressAuditEnable or false) ../../system/security/egress-audit.nix
  ++ lib.optional (systemSettings.postfixRelayEnable or false) ../../system/app/postfix-relay.nix
  ++ lib.optional (systemSettings.openclawSanitizersEnable or false) ../../system/app/openclaw.nix
  ++ lib.optional (systemSettings.openclawMatrixBridgeEnable or false) ../../system/app/openclaw-matrix-bridge.nix
  ++ lib.optional (systemSettings.vpsResticBackupEnable or false) ../../system/app/restic-backup-vps.nix
  ++ lib.optional (systemSettings.nasResticBackupEnable or false) ../../system/app/restic-backup-nas.nix
  ++ lib.optional (systemSettings.nfsServerEnable or false) ../../system/hardware/nfs_server.nix
  ++ lib.optional (systemSettings.llamaWakeProxyEnable or false) ../../system/app/llama-wake-proxy.nix
  ++ lib.optional (systemSettings.litellmEnable or false) ../../system/app/litellm.nix;

  # ==========================================================================
  # Boot — real bootloader (not LXC)
  # ==========================================================================
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # LUKS: passphrase typed on the Netcup VNC console (systemd stage 1 prompt, like DESK/NAS; initrdSystemdEnable).
  # Initrd SSH on :2222 removed 2026-10-25 (AINF-510): it was the only permanently public SSH surface and Diego
  # never unlocked through it; the `ip=` kernel param only served it (dead in stage 2, measured).
  # boot.initrd.luks.devices."cryptroot" comes from hardware-configuration.nix.
  boot.initrd.availableKernelModules = [
    "ata_piix" "uhci_hcd" "virtio_pci" "sr_mod" "virtio_blk"
  ];

  # ==========================================================================
  # Kernel hardening (public-facing VPS)
  # ==========================================================================
  boot.kernel.sysctl = {
    # Swap tuning
    "vm.swappiness" = 10;
    # SYN flood protection
    "net.ipv4.tcp_syncookies" = 1;
    # Prevent IP spoofing
    "net.ipv4.conf.all.rp_filter" = 1;
    "net.ipv4.conf.default.rp_filter" = 1;
    # Ignore ICMP redirects (MITM prevention)
    "net.ipv4.conf.all.accept_redirects" = 0;
    "net.ipv4.conf.default.accept_redirects" = 0;
    "net.ipv4.conf.all.send_redirects" = 0;
    # Ignore source-routed packets
    "net.ipv4.conf.all.accept_source_route" = 0;
    # Log martian packets
    "net.ipv4.conf.all.log_martians" = 1;
    # Disable ICMP broadcast echo (smurf attack prevention)
    "net.ipv4.icmp_echo_ignore_broadcasts" = 1;
    # Allow rootless Docker to bind ports 80+
    "net.ipv4.ip_unprivileged_port_start" = 80;
    # Kernel hardening
    "kernel.dmesg_restrict" = 1;
    "kernel.kptr_restrict" = 2;
    "kernel.yama.ptrace_scope" = 1;
    "net.core.bpf_jit_harden" = 2;
    "kernel.unprivileged_bpf_disabled" = 1;
    "kernel.perf_event_paranoid" = 3;
    "fs.protected_hardlinks" = 1;
    "fs.protected_symlinks" = 1;
    "fs.suid_dumpable" = 0;
    # Disable IPv6 (SEC-VPS-003: prevents bypass of IPv4-only bindings/fail2ban)
    "net.ipv6.conf.all.disable_ipv6" = 1;
    "net.ipv6.conf.default.disable_ipv6" = 1;
  } // lib.optionalAttrs (systemSettings.ipNonlocalBind or false) {
    "net.ipv4.ip_nonlocal_bind" = 1;
  };

  # ==========================================================================
  # Nix settings
  # ==========================================================================
  nix.package = pkgs.nixVersions.stable;
  # access-tokens intentionally omitted: /etc/nix/nix.conf is a world-readable
  # store file. The PAT is written to 0600 per-user nix.conf files at activation
  # instead — see system/security/nix-access-token.nix.
  nix.extraOptions = ''
    experimental-features = nix-command flakes
  '';

  nix.nixPath = [ "nixpkgs=flake:nixpkgs" ];

  # Automatic garbage collection
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 8d";
  };

  # Hard-link identical files in the store. GC alone never dedups, so duplicates
  # accumulate forever (a first optimise on a long-lived machine can reclaim tens
  # of GB). The workstation profiles have had this; the server profiles never did.
  nix.optimise = {
    automatic = true;
    dates = [ "weekly" ];
  };

  # nixTrustAdminUsers = false (lib/defaults.nix): only NixOS's own "root" stays trusted. Whoever is trusted is root, through
  # the daemon (AINF-675). The farm and the builds of DESK and X13 do not depend on it: they are nixfarm, which never was, and
  # nix-ssh, which nix.sshServe trusts by itself.
  nix.settings.trusted-users = lib.mkIf (systemSettings.nixTrustAdminUsers or true) [ "root" "@wheel" ];

  nixpkgs.config.allowUnfree = true;

  # Allow insecure packages (olm for Matrix E2E encryption)
  nixpkgs.config.permittedInsecurePackages = [
    "olm-3.2.16"
  ];

  # ==========================================================================
  # Documentation (disabled to reduce build time)
  # ==========================================================================
  documentation.enable = false;
  documentation.nixos.enable = false;
  documentation.man.enable = false;
  programs.command-not-found.enable = false;

  # ==========================================================================
  # Networking — systemd-networkd with static IP
  # ==========================================================================
  networking.hostName = systemSettings.hostname;
  networking.useDHCP = false;
  networking.networkmanager.enable = false;
  networking.useNetworkd = lib.mkDefault systemSettings.useNetworkd;
  systemd.network.enable = lib.mkDefault systemSettings.useNetworkd;
  # networkd turns resolved on by mkDefault; it then opened LLMNR 0.0.0.0:5355 + mDNS 5353 on a
  # server (AINF-499, 2026-10-23). The VPS does not import profiles/homelab/base.nix, so set it here.
  # 26.05: services.resolved.llmnr/extraConfig are gone (extraConfig = hard eval error); settings.Resolve.* is the structured form.
  services.resolved.settings.Resolve = { LLMNR = "false"; MulticastDNS = "no"; };

  systemd.network.networks."10-${systemSettings.vpsInterface}" = {
    matchConfig.Name = systemSettings.vpsInterface;
    address = [ systemSettings.vpsStaticCidr ];
    gateway = [ systemSettings.vpsGateway ];
    dns = systemSettings.nameServers;
  };

  networking.nameservers = systemSettings.nameServers;
  networking.search = systemSettings.dnsSearchDomains;

  # Firewall — refused-connection logging is a flag: ~20k kernel lines/day on VPS_PROD with nothing reading them (AINF-471)
  networking.firewall.logRefusedConnections = systemSettings.firewallLogRefusedConnections or true;
  networking.firewall.logReversePathDrops = true;

  # SEC-DOCKER-DB-003: Defense-in-depth — explicit DROP for database ports on public interface.
  # These ports are already absent from allowedTCPPorts, but explicit DROP prevents accidental
  # exposure if firewall rules change. Only blocks traffic on ens3 (public); localhost, Tailscale
  # (tailscale0), and WireGuard (wg0) remain unaffected.
  networking.firewall.extraCommands = ''
    iptables -A INPUT -i ${systemSettings.vpsInterface} -p tcp --dport 5432 -j DROP
    iptables -A INPUT -i ${systemSettings.vpsInterface} -p tcp --dport 3306 -j DROP
    iptables -A INPUT -i ${systemSettings.vpsInterface} -p tcp --dport 6379 -j DROP
    iptables -A INPUT -i ${systemSettings.vpsInterface} -p tcp --dport 6432 -j DROP
  '' + lib.optionalString (systemSettings.firewallTailnetDbRestrict or false) (
    # AINF-470: the scoping lives in the mangle PREROUTING table, in its own chain. Measured 2026-10-23:
    # (1) rules in nixos-fw never matched — tailscaled's `ts-input` chain ACCEPTs every tailscale0 packet
    # before INPUT reaches nixos-fw; (2) `-I INPUT 1` worked after a firewall reload but NOT after a reboot:
    # tailscaled starts later and inserts `-j ts-input` above them (and would again on every restart).
    # tailscaled touches filter (ts-input/ts-forward) and nat only, never mangle PREROUTING, which every
    # incoming packet traverses before filter INPUT. IPv4 only: none of these ports listens on IPv6.
    let
      dports = lib.concatMapStringsSep "," toString (systemSettings.firewallTailnetDbPorts or [ 5432 6432 3306 6379 ]);
      allow = systemSettings.firewallTailnetDbAllowFrom or [ ];
    in ''
      iptables -t mangle -N nixos-fw-dbscope 2>/dev/null || iptables -t mangle -F nixos-fw-dbscope
    '' + lib.concatMapStrings (src: ''
      iptables -t mangle -A nixos-fw-dbscope -s ${src} -j RETURN
    '') allow + ''
      iptables -t mangle -A nixos-fw-dbscope -j DROP
      iptables -t mangle -D PREROUTING -i tailscale0 -p tcp -m multiport --dports ${dports} -j nixos-fw-dbscope 2>/dev/null || true
      iptables -t mangle -D PREROUTING -i wg0 -p tcp -m multiport --dports ${dports} -j nixos-fw-dbscope 2>/dev/null || true
      iptables -t mangle -I PREROUTING 1 -i tailscale0 -p tcp -m multiport --dports ${dports} -j nixos-fw-dbscope
      iptables -t mangle -I PREROUTING 2 -i wg0 -p tcp -m multiport --dports ${dports} -j nixos-fw-dbscope
    '') + lib.optionalString ((systemSettings.firewallContainerLoopbackBlockPorts or [ ]) != [ ]) (
    # AINF-494 (2026-10-23): containers reach the host's 127.0.0.1 listeners as uid-owned traffic of the
    # rootless docker user (slirp4netns). Refuse that uid on lo for the admin/metrics ports; the bots that
    # run as the same uid (infra-bot → 9093, plane-bot) must keep their ports OUT of this list.
    let
      uid = userSettings.username;
    in ''
      iptables -N nixos-fw-ctr-lo 2>/dev/null || iptables -F nixos-fw-ctr-lo
      # Processes started with the lo-admin supplementary group (infra-bot → 9090/9093) pass; the
      # containers never carry it. Not `-m cgroup --path`: resolved once at rule load, it silently
      # stops matching after docker.service restarts and fails to load while the unit is down.
      iptables -A nixos-fw-ctr-lo -p tcp -m owner --gid-owner lo-admin --suppl-groups -j RETURN
      iptables -A nixos-fw-ctr-lo -p tcp -j REJECT --reject-with tcp-reset
    '' + lib.concatMapStrings (ports: ''
      iptables -D OUTPUT -o lo -p tcp -m owner --uid-owner ${uid} -m multiport --dports ${ports} -j nixos-fw-ctr-lo 2>/dev/null || true
      iptables -I OUTPUT 1 -o lo -p tcp -m owner --uid-owner ${uid} -m multiport --dports ${ports} -j nixos-fw-ctr-lo
    '') ctrLoPortGroups
    ) + lib.concatMapStrings (p: ''
      # AINF-565: an allow-list, not the uid deny-list above. The backend on this port trusts a header (Baby Buddy
      # REVERSE_PROXY_AUTH = Remote-User), so ANY local uid reaching it — root, nobody, a native service proxying with
      # custom headers, infra-bot (lo-admin) — could claim any user; measured 2026-11-22: `sudo -u nobody curl` = 200.
      # Replies leave from sport ${toString p}, so only new connections TO the port are matched.
      iptables -D OUTPUT -o lo -p tcp --dport ${toString p} -m owner ! --uid-owner nginx -j REJECT --reject-with tcp-reset 2>/dev/null || true
      iptables -I OUTPUT 1 -o lo -p tcp --dport ${toString p} -m owner ! --uid-owner nginx -j REJECT --reject-with tcp-reset
    '') (systemSettings.firewallLoopbackNginxOnlyPorts or [ ])
    + lib.optionalString (systemSettings.firewallEgressObserveEnable or false) (
    # AINF-498 egress, phase 1 = observe only (2026-11-04, review ~2026-11-11): NEW public connections of
    # the rootless docker uid (every container's traffic leaves as slirp4netns/pasta of this uid) to a
    # port outside the expected set are LOGged (kernel journal, prefix "egress-odd: ", shipped to the NAS)
    # and counted; nothing is dropped. Review: `journalctl -k --grep egress-odd --since -7d`, then decide a
    # default-deny per destination. Private/tailnet/loopback destinations are not egress.
    let
      uid = userSettings.username;
      tcp = lib.concatMapStringsSep "," toString (systemSettings.firewallEgressExpectedTcpPorts or [ 80 443 ]);
      udp = lib.concatMapStringsSep "," toString (systemSettings.firewallEgressExpectedUdpPorts or [ 53 123 443 ]);
    in ''
      iptables -N nixos-fw-egress-obs 2>/dev/null || iptables -F nixos-fw-egress-obs
      for n in 0.0.0.0/8 127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 224.0.0.0/4; do
        iptables -A nixos-fw-egress-obs -d "$n" -j RETURN
      done
      iptables -A nixos-fw-egress-obs -p tcp -m multiport --dports ${tcp} -j RETURN
      iptables -A nixos-fw-egress-obs -p udp -m multiport --dports ${udp} -j RETURN
      iptables -A nixos-fw-egress-obs -p icmp -j RETURN
      # Count before the limit: a rule's counter only moves when all its matches pass, -m limit included.
      iptables -A nixos-fw-egress-obs -m comment --comment egress-odd-count
      iptables -A nixos-fw-egress-obs -m limit --limit 10/min --limit-burst 20 -j LOG --log-prefix "egress-odd: " --log-uid
      iptables -A nixos-fw-egress-obs -j RETURN
      iptables -D OUTPUT -m owner --uid-owner ${uid} -m conntrack --ctstate NEW -j nixos-fw-egress-obs 2>/dev/null || true
      iptables -A OUTPUT -m owner --uid-owner ${uid} -m conntrack --ctstate NEW -j nixos-fw-egress-obs
    '');
  users.groups.lo-admin = lib.mkIf ((systemSettings.firewallContainerLoopbackBlockPorts or [ ]) != [ ]) { };
  networking.firewall.extraStopCommands = ''
  '' + lib.concatMapStrings (p: ''
    iptables -D OUTPUT -o lo -p tcp --dport ${toString p} -m owner ! --uid-owner nginx -j REJECT --reject-with tcp-reset 2>/dev/null || true
  '') (systemSettings.firewallLoopbackNginxOnlyPorts or [ ]) + lib.concatMapStrings (ports: ''
    iptables -D OUTPUT -o lo -p tcp -m owner --uid-owner ${userSettings.username} -m multiport --dports ${ports} -j nixos-fw-ctr-lo 2>/dev/null || true
  '') ctrLoPortGroups + ''
    iptables -F nixos-fw-ctr-lo 2>/dev/null || true
    iptables -X nixos-fw-ctr-lo 2>/dev/null || true
    iptables -D OUTPUT -m owner --uid-owner ${userSettings.username} -m conntrack --ctstate NEW -j nixos-fw-egress-obs 2>/dev/null || true
    iptables -F nixos-fw-egress-obs 2>/dev/null || true
    iptables -X nixos-fw-egress-obs 2>/dev/null || true
    iptables -D INPUT -i ${systemSettings.vpsInterface} -p tcp --dport 5432 -j DROP || true
    iptables -D INPUT -i ${systemSettings.vpsInterface} -p tcp --dport 3306 -j DROP || true
    iptables -D INPUT -i ${systemSettings.vpsInterface} -p tcp --dport 6379 -j DROP || true
    iptables -D INPUT -i ${systemSettings.vpsInterface} -p tcp --dport 6432 -j DROP || true
  '' + lib.optionalString (systemSettings.firewallTailnetDbRestrict or false) (
    let
      dports = lib.concatMapStringsSep "," toString (systemSettings.firewallTailnetDbPorts or [ 5432 6432 3306 6379 ]);
    in ''
      iptables -t mangle -D PREROUTING -i tailscale0 -p tcp -m multiport --dports ${dports} -j nixos-fw-dbscope 2>/dev/null || true
      iptables -t mangle -D PREROUTING -i wg0 -p tcp -m multiport --dports ${dports} -j nixos-fw-dbscope 2>/dev/null || true
      iptables -t mangle -F nixos-fw-dbscope 2>/dev/null || true
      iptables -t mangle -X nixos-fw-dbscope 2>/dev/null || true
    '');

  # ==========================================================================
  # Timezone and locale
  # ==========================================================================
  time.timeZone = systemSettings.timezone;
  i18n.defaultLocale = systemSettings.locale;
  i18n.extraLocaleSettings = {
    LC_TIME = systemSettings.timeLocale;
  };

  # ==========================================================================
  # User account
  # ==========================================================================
  users.users.${userSettings.username} = {
    isNormalUser = true;
    description = userSettings.name;
    extraGroups = userSettings.extraGroups;
    packages = [ ];
    uid = 1000;
    linger = true; # Keep rootless Docker containers running after logout
  };

  # ==========================================================================
  # System packages
  # ==========================================================================
  environment.systemPackages = systemSettings.systemPackages
    ++ lib.optionals (userSettings.dockerRootlessEnable or false) [
      # docker/docker-compose from pkgs-unstable (stable docker_28 was flagged unmaintained)
      pkgs-unstable.docker
      pkgs-unstable.docker-compose
      pkgs.lazydocker
    ];

  # Server environment variable
  environment.sessionVariables.SERVER_ENV = systemSettings.serverEnv;
  environment.variables.SERVER_ENV = systemSettings.serverEnv;

  programs.fuse.userAllowOther = true;

  # Shell configuration
  environment.shells = with pkgs; [ zsh ];
  users.defaultUserShell = pkgs.zsh;
  programs.zsh.enable = true;

  # ==========================================================================
  # Rootless Docker (VPS security — mutually exclusive with root docker)
  # ==========================================================================
  virtualisation.docker.rootless = lib.mkIf (userSettings.dockerRootlessEnable or false) {
    enable = true;
    setSocketVariable = true;
    # Track docker from pkgs-unstable (stable docker_28 was flagged unmaintained).
    package = pkgs-unstable.docker;
    daemon.settings = {
      "log-driver" = "json-file";
      "log-opts" = { "max-size" = "10m"; "max-file" = "3"; };
      # Explicit DNS — slirp4netns can't reach systemd-resolved stub at 127.0.0.53
      "dns" = [ "1.1.1.1" "9.9.9.9" ];
    }
    # Bound the build cache: it had reached 79 GB by 2026-08-18 because
    # virtualisation.docker.autoPrune only ever wires the ROOT daemon, which is
    # disabled here (dockerEnable = false). See lib/docker-buildkit-gc.nix.
    // (import ../../lib/docker-buildkit-gc.nix { });
  };

  # Rootless daemon housekeeping (host-loopback env, GC-proof /etc/static in the
  # daemon namespace, weekly dangling-image prune, user-manager reload at
  # activation) lives in system/app/docker-rootless-maintenance.nix.

  # ==========================================================================
  # Journald limits
  # ==========================================================================
  # 26.11: services.journald.extraConfig removed (hard eval error); settings.Journal is the structured journald.conf.
  services.journald.settings.Journal = {
    SystemMaxUse = systemSettings.journaldMaxUse;
    MaxRetentionSec = systemSettings.journaldMaxRetentionSec;
    Compress = systemSettings.journaldCompress;
  } // lib.optionalAttrs (systemSettings.journaldKeepFree != null) { SystemKeepFree = systemSettings.journaldKeepFree; }
    // lib.optionalAttrs (systemSettings.journaldMaxFileSec != null) { MaxFileSec = systemSettings.journaldMaxFileSec; };
  # 26.05: systemd.coredump.extraConfig removed (hard eval error); settings.Coredump is the structured coredump.conf.
  systemd.coredump.settings.Coredump.MaxUse = lib.mkIf (systemSettings.coredumpMaxUse != null) systemSettings.coredumpMaxUse;

  # mkForce: the generated file's [ "fmask=0022" "dmask=0022" ] would otherwise be concatenated.
  # mkIf on the whole attrset so a false flag never creates a device-less entry. Counted on from the next boot only.
  fileSystems = lib.mkIf systemSettings.bootEspPrivate {
    ${systemSettings.bootMountPath}.options = lib.mkForce [ "fmask=0077" "dmask=0077" ];
  };

  # ==========================================================================
  # Swap file
  # ==========================================================================
  swapDevices = lib.mkIf (systemSettings.swapFileEnable == true) [
    {
      device = "/var/swapfile";
      size = systemSettings.swapFileSyzeGB * 1024;
    }
  ];

  system.stateVersion = systemSettings.systemStateVersion;
}
