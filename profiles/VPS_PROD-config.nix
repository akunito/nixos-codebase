# VPS_PROD Profile Configuration
# Production VPS on Netcup RS 4000 G12 (Nuremberg)
#
# Extends VPS-base-config.nix
#
# Phase 1: Tailscale, Headscale, WireGuard (complete)
# Phase 2a: PostgreSQL, MariaDB, Redis, PgBouncer (complete — empty, ready to receive data)
# Phase 2b: Cloudflared tunnel (complete)
# Phase 2c: Email notifications via LXC_mailer (complete)
# Phase 2d: Grafana + Prometheus monitoring (complete)
# Phase 3a: Postfix relay + Docker infrastructure (complete)

let
  base = import ./VPS-base-config.nix;
  secrets = import ../secrets/domains.nix;
  # AINF-644 P2: the private features (git-crypt; the public snapshot evaluates without them)
  priv = (import ../lib/import-private.nix ./VPS_PROD-private.nix (_: { systemSettings = { }; nginxLocalServices = { };
    firewallLoopbackNginxOnlyPorts = [ ]; prometheusAppTargets = [ ]; homelabDockerStacks = [ ]; })) { inherit secrets; };
  # NAME of the secrets/domains.nix entry (resolved by litellm.nix at activation), not a value.
  mesaDeepseekKeySecret = "deepseekApiKeyMesa";
in
{
  systemSettings = base.systemSettings // {
    hostname = "vps-prod";
    giteaClientEnable = true; # AINF-505: Gitea host keys in known_hosts (origin = Gitea)
    envProfile = "VPS_PROD";
    sshAgentSudoOwnKeys = true; # AINF-663 K: sudo by agent reads only base's sshAgentSudoKeys (desk x13 w11 desk_a), not the secnews/claude-sync service keys (runbook-k step 5)
    installCommand = "$HOME/.dotfiles/install.sh $HOME/.dotfiles VPS_PROD -s -u -d";

    # Auto-updates (weekly Saturday morning, before backup window 19:00-22:00)
    # Off since 2026-10-23 (Diego, right after the 26.05 channel bump): the weekly job ran `nix flake update`
    # on the node's own checkout + rebuild, never fetched origin, and the next deploy's reset --hard reverted
    # its lock — it "succeeded" for 4 months on a dead 25.11 branch. Replaced by the VPS build farm +
    # bot lock commit of AINF-505 (docs/akunito/plans/nix-build-farm-vps-v2.md §1/§3). Timer stopped live too.
    autoSystemUpdateEnable = false;
    autoUserUpdateEnable = false;
    autoSystemUpdateOnCalendar = "Sat *-*-* 08:00:00";
    # AINF-637 ring 2: Saturday 08:20 (Sunday = retry), after the farm's Friday 13:00 lock commit and the NAS ring (Fri 16:30,
    # confirmed by its second pass); the gate holds until NAS_PROD is confirmed/n/a. Docker left alone (-d).
    # nixTrustAdminUsers = false; # STAGED (AINF-675), after scripts/tests/nix-untrusted-user-test.sh --pre-check passes here
    autoSystemDeployEnable = true;
    autoSystemDeployOnCalendar = "Sat,Sun *-*-* 08:20:00"; # AINF-637 ring 2 (Sunday = retry); :20, not :00: the hourly DB dump runs at :00
    autoSystemDeployInstallFlags = "-d";
    autoSystemDeployLockGate = "enforce"; # AINF-637 activated 2026-12-08: held until NAS_PROD confirmed/n/a
    autoSystemDeployLockAfter = [ "NAS_PROD" ];
    autoSystemDeployRecheckAfterHours = 4; # AINF-637 phase 4: second pass → confirmed/suspect
    # AINF-637 phase 5: reboot required on NAS/VPS → Plane ticket (due +7 d) + Telegram (system/app/reboot-ticket.nix)
    rebootNoticeEnable = true;
    rebootTicketEnable = true;
    rebootTicketProfiles = [ "NAS_PROD" "VPS_PROD" ];
    rebootTicketChecklists = {
      NAS_PROD = "<ol><li>Only while awake (16:00–23:00; it suspends at 23:00) and not during the 19:00 restic run.</li><li><code>sudo reboot</code>, then unlock LUKS through initrd SSH (<code>/unlock-nas</code>).</li><li>Check <code>uname -r</code> = the new kernel, <code>zpool status -x</code>, <code>nvidia-smi</code>, <code>sudo post-deploy-check</code>.</li><li>Runbook: <code>docs/akunito/infrastructure/services/nas.md</code>.</li></ol>";
      VPS_PROD = "<ol><li>Outside 19:00–20:00 (restic) and :00–:02 (hourly DB dumps).</li><li><code>sudo reboot</code>, then unlock LUKS on the Netcup VNC console. Every node falls back to the GitHub mirror while Gitea is down.</li><li>Check <code>uname -r</code> = the new kernel and <code>sudo post-deploy-check</code>.</li></ol>";
    };
    autoUpgradeRestartDocker = true;
    autoUserUpdateBranch = "release-25.11";

    # System packages (extends base with database CLI tools)
    systemPackages = pkgs: pkgs-unstable:
      (base.systemSettings.systemPackages pkgs pkgs-unstable) ++ [
        pkgs.postgresql_17
        pkgs.mariadb
        pkgs.redis
        pkgs.curl  # For healthchecks
        pkgs.olm  # libolm for Matrix bot E2E encryption
        pkgs.gitleaks  # Secret scanning for repo audits
      ];

    # ============================================================================
    # SOFTWARE & FEATURE FLAGS - Centralized Control
    # ============================================================================

    # === Tailscale (Phase 1 — first thing needed) ===
    # Pull prebuilt paths from DESK's harmonia cache before cache.nixos.org
    # (priority 30 vs 40) over Tailscale. Extra substituter only — cache.nixos.org
    # stays, and fallback + connect-timeout mean a sleeping DESK costs seconds.
    # DESK (NixOS) and DESK_W11 (same box booted into Windows) — whichever is up
    # serves; scripts/warm-binary-caches.sh drops the one that does not answer.
    # AINF-505 phase 1: this host SERVES the fleet cache (harmonia, tailscale0 only; port 5000 refused to the
    # rootless-docker uid on lo below) and runs the build farm; it still pulls from DESK's cache for what it
    # has not built itself. DESK_W11 dropped (off most of the time: 5 s timeout per path, ~45 s per deploy).
    nixBinaryCacheServeEnable = true;
    nixStoreSourceSweepEnable = true; # 34 decrypted copies were in this store on 2026-10-24, all servable
    nixBuildFarmEnable = true;
    nixBuildFarmWeeklyEnable = true; # Fri 13:00 lock bump
    nixBuildFarmCommit = true; # AINF-637 activated 2026-12-08: the bot commits the green weekly lock to main (never over a rolling record)
    nixBuildFarmRevert = true; # a failed gate ring of the bot's lock -> the previous lock back on main
    nixBuildFarmRolloutAlerts = true; # Telegram: lock proven / still rolling after 54 h
    # LAPTOP_YOGA is out until per-profile hardware files exist (its LUKS keyfile device comes from a hardware-configuration.nix
    # that only exists on the Yoga; the farm evaluates with whatever is committed — v1 §4 of the plan).
    nixBuildFarmProfiles = [ "VPS_PROD" "NAS_PROD" "DESK" "LAPTOP_X13" "DESK_W11" "LAPTOP_A" "DESK_A" ];
    nixBuildFarmRolloutRings = [ "NAS_PROD" "VPS_PROD" "DESK_A" "LAPTOP_A" "LAPTOP_YOGA" ]; # AINF-637: the autoSystemDeploy nodes
    # Keep equal to the union of the profiles' autoSystemDeployLockAfter (VPS: NAS_PROD; DESK_A, LAPTOP_A/YOGA: VPS_PROD):
    # a module here cannot read other configurations. Only these decide "done"; the rest is recorded for information.
    nixBuildFarmRolloutGateRings = [ "NAS_PROD" "VPS_PROD" ];
    # AINF-706: each ring's phase is read only from its own node_exporter (prometheusRemoteTargets names below; "monitoring"
    # = this host's own exporter). LAPTOP_A/LAPTOP_YOGA are onlineGate targets: offline = no scrape = pending, as before.
    nixBuildFarmRolloutInstances = { NAS_PROD = "nas"; VPS_PROD = "monitoring"; DESK_A = "desk_a"; LAPTOP_A = "laptop_a"; LAPTOP_YOGA = "laptop_yoga"; };
    nixBinaryCacheSubstituters = [ "http://100.64.0.5:5000" ];
    nixBuildServeEnable = true; # DESK builds dev changes here (system/app/nix-build-serve.nix)
    nixBuildServeKeys = [
      # DESK root (/var/lib/nix-remote-build/id_ed25519.pub), only from its tailnet IP
      "from=\"100.64.0.5\",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMADwjOBjj6m7x/8dGHUr/WL7cGo4Ezml7rBKslrymYS nix-remote-build@nixosaku"
      # LAPTOP_X13 root, only from its tailnet IP
      "from=\"100.64.0.8\",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICRiqCwsC+p3DnaqplYyO27Iv4ZDKhavJLFozjyuv6+I nix-remote-build@nixosx13aku"
    ];
    nixDaemonCpuQuota = "600%"; # 50 % of 12 cores for farm + remote builds together
    nixBinaryCachePublicKeys = [
      "nixosaku-1:a1t91oU1udPpLWvLr8lWwj2kS5a7lPxhH38p094Ps+s="
      "nixosw11aku-1:AvlQDaw4z34O5P0zgBMmXJKdFN7D4uv/82hCXTWsVqM="
    ];
    tailscaleEnable = true;
    tailscaleLoginServer = "https://${secrets.headscaleDomain}";
    tailscaleAcceptRoutes = true; # Accept routes from home subnet router
    # AINF-462: the home LANs reach this host on two paths. pfSense advertises 192.168.8.0/24
    # and 192.168.20.0/24 to Tailscale and RouteAll is on here, so table 52 (ip rule 5270)
    # outranks main and the reverse lookup for a LAN source answers tailscale0, while home hosts
    # send to 172.26.5.155 through the WireGuard tunnel and arrive on wg0. Strict rpfilter
    # dropped them: 60,933 on 10-18, 62,037 on 10-19, 12,059 in the 24 h to 10-22 17:50 UTC, all
    # IN=wg0, ~all UDP 41641 (NAS 192.168.20.200 5,675; .8.193 3,800; DESK eno1 .8.99 838).
    # Scoped exemption instead of "loose": ens3 keeps its anti-spoof check.
    firewallReversePathExempt = [ { interface = "wg0"; sources = [ "192.168.8.0/24" "192.168.20.0/24" ]; } ];
    # Off: the VPS must keep public DNS (Telegram alerts, ACME) whatever Headscale pushes; it was
    # mandatory while headscaleDnsGlobal pointed at pfSense (2026-10-22..2026-11-12). The delegates
    # route the tailnet domain and local.akunito.com (not home.arpa) through resolved without
    # tailscaled owning resolv.conf.
    tailscaleAcceptDns = false;
    tailscaleDnsDelegates = [
      { domain = "tailnet.${secrets.headscaleDomain}"; dns = [ "100.100.100.100" ]; search = true; } # vpsResticTarget = "nas-aku" is a short name
      # No search here: resolved expands a single label in every search-owning scope in parallel and the
      # first NOERROR wins, even an empty one. pfSense answers nas-aku.local NODATA (Cloudflare SOA,
      # negative TTL 1800 s) and the tailnet A lives 600 s, so 10-30 min after a lookup `nas-aku` failed
      # in ~4 ms (measured VPS 2026-10-27: restic services/nextcloud first attempts, 10-23..10-27).
      { domain = secrets.wildcardLocal; dns = [ "100.64.0.7" ]; }
    ];

    # === Package Modules ===
    systemBasicToolsEnable = true;
    systemNetworkToolsEnable = false;

    # === Development Tools & AI ===
    secnewsInventoryEnable = true; # AINF-533: pipeline inventory over a forced-command key
    secnewsInventoryKeys = [
      "from=\"100.64.0.5\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOc/sjJiL9kY+vuM3vjMu4gg7/01GolWEY1EAfvv7ffK secnews@DESK"
      "from=\"100.64.0.8\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBPdwL3RvmqbzosX07udoQbM16xPiTbl8rCFkqA3tIeM secnews@X13"
    ];
    secnewsClaimEnable = true; # per-day run lock for DESK/X13
    secnewsFallbackEnable = true; # AINF-533: AI-free run at 15:00 if DESK/X13 did not run today
    amdgpuPinCheckEnable = true; # AINF-616: weekly check of the DESK/DESK_A amdgpu kernel+firmware pin -> Plane ticket for Claude
    claudeCodeEnable = true; # Lightweight Claude Code (CLI + settings + MCP) for Matrix bot interface
    planeApiToken = secrets.planeApiToken; # Plane API token for Claude Code MCP
    claudeMcpEnvFromSecrets = true; # AINF-504: Plane MCP creds only in /etc/secrets/claude-mcp.env
    # Internal Tailscale vhost, NOT the public host: plane.<publicDomain> sits
    # behind Cloudflare Access, which rejects at the edge before Plane ever sees
    # the API token — the MCP just gets the Access login page as HTML.
    planeApiUrl = "https://plane.${secrets.wildcardLocal}";
    planeWorkspaceSlug = "akuworkspace";

    # === System Services (ALL DISABLED — not needed on VPS) ===
    sambaEnable = false;
    sunshineEnable = false;
    wireguardEnable = false;
    xboxControllerEnable = false;
    appImageEnable = false;

    # === VPN Services (Phase 1 — Headscale + WireGuard) ===
    headscaleEnable = true;
    headscaleLogLevel = "warn"; # AINF-467: at info 98 % of ~1,400 lines/h were gin access lines (ping-response/GET /)
    headscaleDomain = secrets.headscaleDomain;
    headscalePort = 8080; # Internal; nginx terminates TLS on 443
    acmeEmail = secrets.acmeEmail; # For Let's Encrypt certificate
    # Split DNS: remote Tailscale clients resolve *.local.akunito.com via pfSense
    # Uses pfSense Tailscale IP (100.64.0.7) so DNS works over mesh without subnet routing
    # home.arpa (pfSense's own domain): pfsense.home.arpa resolved away while pfSense was the global
    # resolver (Pixel test 2026-10-22); 1.1.1.1 and 9.9.9.9 answer NXDOMAIN for it (measured 2026-11-12).
    headscaleDnsSplit = { "${secrets.wildcardLocal}" = [ "100.64.0.7" ]; "home.arpa" = [ "100.64.0.7" ]; };
    # Public resolvers, NOT pfSense (again since 2026-11-12; also the value before AINF-450, 2026-10-22).
    # With pfSense here every accept-dns client sent home, through the tunnel, every query quad-100 does
    # not answer itself (tailnet names, extra_records). Measured cost, 2026-11-10: the ISP router lost power
    # 19:48-20:59 and X13 on the Pixel hotspot resolved nothing public (its tailscaled log: Resolvercfg
    # Routes {.:[100.64.0.7]}, OS nameserver 100.100.100.100).
    # Outside local.akunito.com and home.arpa (both still routed to it) pfSense has no names: its only
    # non-default local zones are those two (`unbound-control list_local_zones`, 2026-11-12), no domain
    # overrides, no DHCP registration, no blocklists, and it forwards to these same two providers over DoT.
    # PTR lookups for 192.168.x now go to the public resolvers.
    # tailscaled reaches well-known resolvers by DoH first and plain UDP 500 ms later, outside the tunnel
    # while no exit node is selected (with one it sends all DNS to the exit node and drops these split
    # routes: ipn/ipnlocal/node_backend.go; net/dns/resolver/forwarder.go, v1.104.4). The tailnet has none.
    # So a name that exists publicly resolves on a roaming client without home, Headscale or any peer.
    # Only the split zones still need ACL reach to 100.64.0.7:53, and only names under them stall while
    # pfSense is unreachable (jellyfin.local.akunito.com and pfsense.home.arpa: no answer within 20 s, X13
    # 2026-11-12 with the replies from 100.64.0.7 dropped; quad-100 sends no reply while pfSense is silent
    # and gives up after 10 s, so glibc's 5 s x 2 attempts x 2 nameservers applies); the VPS names are
    # extra_records and resolve with home down.
    # v6 addresses: only for the plain-UDP fallback on a v6-only network; DoH already dials both providers'
    # v4 and v6 addresses whichever one is listed (net/dns/publicdns).
    headscaleDnsGlobal = [ "1.1.1.1" "9.9.9.9" "2606:4700:4700::1111" "2620:fe::fe" ];
    # No search domain for local.akunito.com (removed 2026-11-12; pushed since 2026-02-23). Measured on X13
    # with accept-dns on and the replies from 100.64.0.7 dropped: a dotted name that does not exist took
    # 25 s to fail and a single-label one more than 20 s, because glibc retries a name that failed as typed
    # under each search domain, and the candidate under local.akunito.com goes to pfSense, where it costs
    # 20 s (2 nameservers x 2 attempts x 5 s, glibc defaults). Cost: no short names (`gitea`) on accept-dns
    # clients; DESK and X13 at home never had them (their search list is home.arpa). The tailnet base
    # domain is still a search domain (Headscale always pushes it with MagicDNS).
    headscaleDnsSearchDomains = [ ];
    # AkuCraft friendly name — MagicDNS A record so Minecraft clients can use a
    # hostname instead of the IP. Every server lives on the NAS since AINF-401
    # (survival :25565, creative :25566, solo :25567, staging :25599), so it
    # points there. pfSense carries the same record for LAN resolvers.
    headscaleExtraDnsRecords = [
      { name = "akucraft.${secrets.wildcardLocal}"; type = "A"; value = "100.64.0.1"; }
    ];
    # Telegram bot posting AkuCraft server up/down + player join/leave to the
    # AkuCraft group. No-ops until akucraftTelegramBotToken/ChatId are set in secrets.
    akucraftStatusBotEnable = true;
    # Telegram only "for now" (AINF-401, 2026-09-30): nobody is playing, the
    # survival server moved to the NAS as an on-demand stack, and the Discord
    # half (announcements, slash commands, /ask, /map, /invite) is disconnected.
    # The secrets stay; flipping this back is all it takes to reconnect — plus
    # the LiteLLM `akucraft-support` alias below, which /ask needs.
    akucraftDiscordEnable = false;

    # Plane Telegram bot (@aku_plane_bot): one forum group per audience, scope = planeBotChats.
    planeBotEnable = true;
    planeBotToken = secrets.planeBotToken or "";
    planeBotChats = secrets.planeBotChats or { };
    planeBotUsers = secrets.planeBotUsers or { };
    planeBotSyncAlias = "diego"; # member of every in-scope project; fills the mirror
    planeBotPublicUrl = "https://plane.${secrets.publicDomain}";
    planeBotWebhookSecret = secrets.planeBotWebhookSecret or ""; # instant events; polling stays as reconciliation
    planeBotPollSeconds = 300; # AINF-460: webhook delivers events; 60 s polling wrote 15.7k api_activity_logs rows/day
    planeBotWebhookDebug = false; # payload samples verified 2026-09-11; flip on to capture new shapes
    planeBotKumaPushUrl = secrets.planeBotKumaPushUrl or ""; # Kuma push heartbeat after every sync pass

    # Plane regression suite: `plane-deploy` is the only way Plane changes (APLANE-14).
    planeTestsEnable = true;
    # /ask - private LLM support in Discord, through the LiteLLM gateway below.
    akucraftAskEnable = true;
    akucraftAskDailyQuota = 25;
    akucraftAskQuotaOverrides = { Akunito = 60; }; # applies once Akunito has /link-ed
    # Raised from the 6000 default: selection is per-question now, and the
    # longest published guide is ~6.3k on its own. At 6000 the best match
    # could not fit at all and arrived truncated.
    akucraftAskGuideMaxChars = 12000;
    # Both of these were raised on 2026-08-16 to protect a Chunky pregeneration
    # of the Overworld out to +-12000, which the normal 45-minute idle stop would
    # have killed within the first hour. It finished at 05:45 on 2026-08-17
    # (2,253,001 chunks, 100.00%, 13h30m, 2304 region files spanning region
    # -24..23 on both axes), so they are back to normal.
    akucraftIdleStopMinutes = 45;
    akucraftStopLockReason = "";
    # AkuTest is the second account used to try things in production without
    # putting Akunito's own character at risk. Nothing it does reaches Discord
    # or Telegram - including the names of bosses that are still secret.
    akucraftHiddenPlayers = [ "AkuTest" ];

    wireguardServerEnable = true;
    wireguardServerEgressFilter = true; # AINF-500 phase 2b: VPS processes cannot use wg0 to reach the LAN
    headscaleNodeAdminEnable = true; # AINF-496: /lost + weekly stale-node report; only tag:mc-guest nodes expire
    sshKnownSources = [ "100.64.0.5" "100.64.0.7" "100.64.0.8" "100.64.0.11" "100.64.0.15" "172.26.5.1" "127.0.0.1" ]; # AINF-498: DESK, pfSense, X13, DESK_A (akunito key, AINF-608, Diego 2026-11-29), DESK_W11, WG gw; anything else logging in = critical
    sshUnknownKeyAlertEnable = true; # AINF-622: alert on a login by a key not declared in this profile (identity, any source)
    journalUploadEnable = true; # AINF-498: journal copy on the NAS (resumes from its cursor after the NAS sleeps)
    journalUploadUrl = "http://100.64.0.1:19532";
    infraStaleNodeIgnore = [ "nixosaga" ]; # LAPTOP_A is broken and left alone (Diego 2026-11-04): keep it out of the weekly list
    wireguardServerPort = 51820;
    wireguardServerIp = "172.26.5.155/24";
    wireguardServerPrivateKeyFile = "/etc/secrets/wireguard/private.key";
    wireguardServerPeers = [
      {
        publicKey = secrets.pfsenseWireguardPubkey;
        presharedKeyFile = "/etc/secrets/wireguard/psk.key";
        allowedIPs = [ "192.168.8.0/24" "192.168.20.0/24" "172.26.5.1/32" ];
        persistentKeepalive = 25;
        name = "pfsense";
      }
    ];
    wireguardServerMetricsEnable = true;
    # AINF-497: the tunnel is a recovery path, not a trusted LAN: ssh + tailscale direct only (ICMP implicit).
    wireguardServerTrustInterface = false;
    wireguardServerAllowedTCPPorts = [ 56777 ];
    wireguardServerAllowedUDPPorts = [ 41641 ];

    # === Docker subnet access for rootless Docker containers (SEC-DOCKER-DB-001) ===
    # Per-user-per-database ACLs. NOTE (Opus audit 2026-11-09, ss -tn): rootless containers reach 5432 as 127.0.0.1, which the
    # host-wide `127.0.0.1/32 all all scram` rule matches first — these lines are inert today; isolation = per-role passwords.
    # 10.0.0.0/8 covers slirp4netns NAT (rootless Docker); 172.16.0.0/12 covers Docker bridge networks.
    postgresqlServerAuthentication = ''
      host    plane              plane           10.0.0.0/8        scram-sha-256
      host    plane              plane           172.16.0.0/12     scram-sha-256
      host    rails_database_prod liftcraft      10.0.0.0/8        scram-sha-256
      host    rails_database_prod liftcraft      172.16.0.0/12     scram-sha-256
      host    vaultwarden        vaultwarden     10.0.0.0/8        scram-sha-256
      host    vaultwarden        vaultwarden     172.16.0.0/12     scram-sha-256
      host    n8n                n8n             10.0.0.0/8        scram-sha-256
      host    n8n                n8n             172.16.0.0/12     scram-sha-256
      host    linkwarden         linkwarden      10.0.0.0/8        scram-sha-256
      host    linkwarden         linkwarden      172.16.0.0/12     scram-sha-256
      host    ryot               ryot            10.0.0.0/8        scram-sha-256
      host    ryot               ryot            172.16.0.0/12     scram-sha-256
      host    babybuddy          babybuddy       10.0.0.0/8        scram-sha-256
      host    babybuddy          babybuddy       172.16.0.0/12     scram-sha-256
    '';
    # AINF-470: tailnet DB access only from Diego's workstations (DESK 100.64.0.5, LAPTOP_X13 100.64.0.8, DESK_W11 100.64.0.15:
    # DBeaver 5432/3306, ~/.pgpass 5432/6432, postgres MCP). Everything else on tailscale0 (NAS, Aga's machines, phones, pfSense SNAT)
    # and all of wg0 is refused. Containers are unaffected (they arrive as 127.0.0.1 via slirp4netns).
    firewallTailnetDbRestrict = true;
    firewallTailnetDbAllowFrom = [ "100.64.0.5" "100.64.0.8" "100.64.0.15" ];
    # AINF-470 (b)+(a): the databases listen only on loopback (rootless containers arrive there via
    # 10.0.2.2 → 127.0.0.1, host loopback enabled) and the tailnet IP (DESK/X13/W11 DBeaver, pgpass,
    # redis-db), not on ens3/wg0/bridges. The mangle scope above stays as the second layer.
    databaseListenAddresses = [ "127.0.0.1" "100.64.0.6" ];
    ipNonlocalBind = true; # 100.64.0.6 exists only once tailscaled is up
    mariadbServerUserHosts = [ "127.0.0.1" "100.64.0.5" "100.64.0.8" "100.64.0.15" ]; # AINF-499: no '%' accounts
    # AINF-462: strict rp_filter dropped tailscale/WireGuard packets that arrive on one interface while the
    # reverse route points at another (60k/day via wg0 on 10-18, still 23/day from the home WAN on 10-23).
    firewallReversePathLoose = true;
    # AINF-494: refuse the rootless-docker uid on loopback for the admin/metrics listeners
    # (vaultwarden 8222, grafana 3002, headscale 8080/9191, exporters, prometheus 9090, alertmanager 9093,
    # wireguard exporter 9586, cloudflared metrics 20241). infra-bot runs as the same uid but carries the
    # lo-admin supplementary group, which the chain lets through (2026-11-04: Alertmanager silences were
    # writable from any container).
    firewallContainerLoopbackBlockPorts = [ 8222 3002 8080 9191 9091 9092 9187 9115 9116 9104 9121 5000 9090 9093 9586 20241 ]; # 5000 = harmonia (store read surface)
    firewallLoopbackNginxOnlyPorts = [ 3015 3016 ] ++ priv.firewallLoopbackNginxOnlyPorts; # Baby Buddy (AINF-565) and its link service (AINF-572) trust Remote-User: nginx is the only uid allowed to connect (the private part adds its own)
    # "Login with Pocket ID" in our Android build (AINF-572): Pocket ID user -> the phone account it may log in.
    babybuddyLinkEnable = true;
    babybuddyDigestEnable = true; # 08:00 digest to IRIN (AINF-578 phase 6); needs an image >= 2.11.0-aku8 (off before rolling back to an older one)
    # babybuddyFeedGapAlertEnable stays false: built, off until the parents set a feed_gap_h threshold and decide
    babybuddyLinkAccounts = { akunito = "akunito-pixel"; Aga = "aga-phone"; };
    # The link service's PG role reaches only its own database (Opus audit AINF-572: the catch-all peer line would let
    # it connect to every database on the cluster).
    postgresqlServerLocalAuthPrepend = ''
      local   babybuddy       babybuddy-link                          peer
      local   all             babybuddy-link                          reject
    '';
    firewallEgressObserveEnable = true; # AINF-498 phase 1, observe from 2026-11-04
    firewallEgressExpectedTcpPorts = [ 80 443 22 53 2525 587 465 853 ]; # 22 = git over ssh (GitHub), 2525/587/465 = smtp2go (LiftCraft direct)
    postgresqlServerNetworkClients = [ "100.64.0.5/32" "100.64.0.8/32" "100.64.0.15/32" ]; # AINF-470: pg_hba only for DESK/X13/DESK_W11 (same hosts as the firewall rules); activated with the 2026-10-23 reboot
    # Note: Docker's default pool 172.17–172.31 is exhausted on this host, so
    # newly created bridge networks now land in 192.168.x and fall outside both
    # ranges above. Any future stack that talks to this PostgreSQL must pin its
    # network subnet inside 172.16.0.0/12 (as ~/.homelab/linkwarden does with
    # 172.16.0.0/24, which is below Docker's pool and never auto-assigned).

    # === Database Credentials (from git-crypt encrypted secrets/domains.nix) ===
    dbPlanePassword = secrets.dbPlanePassword;
    dbLiftcraftPassword = secrets.dbLiftcraftPassword;
    dbLinkwardenPassword = secrets.dbLinkwardenPassword;
    dbRyotPassword = secrets.dbRyotPassword;
    dbBabybuddyPassword = secrets.dbBabybuddyPassword;
    dbN8nPassword = secrets.dbN8nPassword;
    dbVaultwardenPassword = secrets.dbVaultwardenPassword;
    vaultwardenAdminToken = secrets.vaultwardenAdminToken;
    dbNextcloudPassword = secrets.dbNextcloudPassword;
    redisServerPassword = secrets.redisServerPassword;

    # === Centralized Database Server (Phase 2a — ENABLED) ===

    # PostgreSQL 17 Server
    postgresqlServerEnable = true;
    postgresqlServerPort = 5432;
    postgresqlServerDatabases = [ "plane" "rails_database_prod" "vaultwarden" "n8n" "linkwarden" "gitea28" "ryot" "babybuddy" ]; # gitea28 = Gitea 28 DB (AINF-638); the frozen 1.27.3 DB "gitea" refuses connections until it is dropped
    postgresqlServerUsers = [
      {
        name = "plane";
        passwordFile = "/etc/secrets/db-plane-password";
        ensureDBOwnership = true;
      }
      {
        name = "linkwarden";
        passwordFile = "/etc/secrets/db-linkwarden-password";
        ensureDBOwnership = true;
      }
      {
        name = "ryot";
        passwordFile = "/etc/secrets/db-ryot-password";
        ensureDBOwnership = true;
      }
      {
        name = "babybuddy";
        passwordFile = "/etc/secrets/db-babybuddy-password";
        ensureDBOwnership = true;
      }
      {
        name = "liftcraft";
        passwordFile = "/etc/secrets/db-liftcraft-password";
        ensureDBOwnership = false; # rails_database_prod owned separately
      }
      {
        name = "vaultwarden";
        passwordFile = "/etc/secrets/db-vaultwarden-password";
        ensureDBOwnership = true;
      }
      {
        name = "n8n";
        passwordFile = "/etc/secrets/db-n8n-password";
        ensureDBOwnership = true;
      }
    ];

    # MariaDB Server
    mariadbServerEnable = true;
    mariadbServerPort = 3306;
    mariadbServerDatabases = [ "nextcloud" ];
    mariadbServerUsers = [
      {
        name = "nextcloud";
        database = "nextcloud";
        passwordFile = "/etc/secrets/db-nextcloud-password";
      }
    ];

    # PgBouncer Connection Pooler
    pgBouncerEnable = true;
    pgBouncerPort = 6432;
    pgBouncerPoolMode = "transaction";
    pgBouncerMaxClientConn = 1000;
    pgBouncerDefaultPoolSize = 20;

    # Redis Server
    redisServerEnable = true;
    redisServerPort = 6379;
    redisServerMaxMemory = "2gb";
    redisServerPasswordFile = "/etc/secrets/redis-password";

    # === Database Backups (Phase 2a — ENABLED) ===
    postgresqlBackupEnable = true;
    mariadbBackupEnable = true;

    # Backup location (local disk — no NFS mount on VPS)
    databaseBackupLocation = "/var/backups/databases";

    # Daily backups (7 days retention, custom + SQL formats)
    databaseBackupStartAt = "*-*-* 02:00:00"; # Daily at 2 AM
    databaseBackupRetainDays = 7;

    # Periodic local backups (custom format only for speed)
    databaseBackupHourlyEnable = true;
    databaseBackupHourlySchedule = "*:00:00"; # PostgreSQL: every hour at :00
    mariadbHourlySchedule = "*-*-* 00,06,12,18:00:00"; # MariaDB: every 6 hours
    databaseBackupHourlyRetainCount = 72; # PostgreSQL: 72 hourly = 3 days; MariaDB: 72 x 6h = 18 days
    # AINF-460: api_activity_logs was 1645 of 1688 MB of plane (plane-bot polling, 14-day upstream retention);
    # plane hourly dump 735 MB -> 6.05 MB without its data (measured 2026-10-22).
    databaseBackupHourlyExcludeTableData = { plane = [ "api_activity_logs" ]; };

    # Redis BGSAVE before backups (ensures cache consistency)
    redisBgsaveBeforeBackup = true;
    redisBgsaveTimeout = 60;

    # === Prometheus Database Exporters (Phase 2a — ENABLED) ===
    prometheusPostgresExporterEnable = true;
    prometheusPostgresExporterPort = 9187;
    prometheusMariadbExporterEnable = true;
    prometheusMariadbExporterPort = 9104;
    prometheusRedisExporterEnable = true;
    prometheusRedisExporterPort = 9121;
    prometheusExporterLocalOnly = true; # Bind all exporters to 127.0.0.1 (SEC-AUDIT-001)

    # === SNMP Exporter (pfSense monitoring — migrated from LXC_monitoring) ===
    prometheusSnmpExporterEnable = true;
    prometheusSnmpCommunity = secrets.snmpCommunity;
    prometheusSnmpv3User = secrets.snmpv3User;
    prometheusSnmpv3AuthPass = secrets.snmpv3AuthPass;
    prometheusSnmpv3PrivPass = secrets.snmpv3PrivPass;
    prometheusSnmpTargets = [
      { name = "pfsense"; host = "192.168.8.1"; module = "pfsense"; }
    ];

    # === Graphite Exporter (DISABLED — TrueNAS migrated to NixOS, metrics now via node-exporter) ===
    prometheusGraphiteEnable = false;

    # === ACME Wildcard Certificate (for *.local.akunito.com) ===
    acmeEnable = true;
    acmeCopyToSharedCerts = false; # No Proxmox shared mount on VPS

    # NFS server removed 2026-09-30 (AINF-401): its only export was
    # romm-library, and the ROMs live on the NAS now (extpool/library).

    # === Vaultwarden (Password Manager — NixOS native, PostgreSQL backend) ===
    vaultwardenEnable = true;
    vaultwardenDomain = "vault.${secrets.publicDomain}";
    # Apex sender: every other service relays as <service>@<publicDomain> and
    # SMTP2GO verifies the apex domain. The old default produced the subdomain
    # vault@vault.<publicDomain>.
    vaultwardenSmtpFrom = "vault@${secrets.publicDomain}";
    vaultwardenPort = 8222;
    vaultwardenDrPushEnable = true; # AINF-511
    vaultwardenDrRecipient = "age1c0a973v0nzdh3hdxp5fwelrpgku4wcym0d0fj95zt5x7j4qtlqssfa778r"; # `sudo vault-dr-keygen` on the NAS prints it

    # === Gitea (private git — NixOS native, Tailscale-only, AINF 2026-10-15) ===
    # Web via nginx-local (gitea.local), SSH on :2223. Its DB (giteaDbName) is also in
    # postgresqlServerDatabases above so the dumps include it. Usage rules:
    # docs/akunito/infrastructure/services/gitea.md.
    giteaEnable = true;
    giteaDomain = "gitea.${secrets.wildcardLocal}";
    giteaPort = 3012;
    giteaSshPort = 2223;
    giteaMailFrom = "git@${secrets.publicDomain}";
    giteaPackagePin = false; # AINF-638 cutover 2026-12-03: 28.4.0 from nixpkgs-stable. Rollback commit (input nixpkgs-gitea kept 14 days): pin true, giteaStateDir/giteaDbName removed (back to /var/lib/gitea + gitea), giteaMirrorEnable = false kept for the first start, "gitea28" → "gitea" in postgresqlServerDatabases — and BEFORE that deploy `ALTER DATABASE gitea ALLOW_CONNECTIONS true` (else database-backup, set -euo pipefail, dies on gitea and skips every other dump). Runbook §7.
    giteaStateDir = "/var/lib/gitea28"; # AINF-638: migrated copy; /var/lib/gitea + DB gitea = frozen 1.27.3 data for rollback (14 days)
    giteaDbName = "gitea28";
    giteaRehearsalEnable = false; # AINF-638 rehearsal container gitea28 — rehearsal done 2026-12-02 (runbook results); module kept for a re-run

    # === Cloudflare Tunnel (Phase 2b — ENABLED) ===
    cloudflaredEnable = true;

    # === Local LLM wake-and-wait proxy (fronts DESK's llama-server) ===
    # Apps use http://100.64.0.6:8090/v1 ; this wakes DESK via pfSense WoL if
    # asleep, waits, then forwards to DESK (100.64.0.5:8090). See memory reference_desk_wol.
    llamaWakeProxyEnable = true;
    llamaWakeProxyListenAddress = "100.64.0.6"; # VPS Tailscale IP
    llamaWakeProxyWolMac = "08:bf:b8:6c:ab:92"; # DESK onboard 2.5GbE (eno1)

    # === LiteLLM gateway (AkuCraft AI: MCA villagers + akucraft-bot /ask) ===
    # Bound to the Tailscale IP because the rootless `minecraft` container
    # cannot reach the host's 127.0.0.1 (verified: 302 in 1.3 ms to this IP).
    # ‼️ Do NOT add port 4000 to the tag:mc-guest headscale ACL.
    litellmEnable = true;
    litellmHost = "100.64.0.6"; # VPS Tailscale IP
    # NOT 4000 (litellm's own default): rpc.statd from the NFS server holds
    # 4000-4002 on this host. litellm does not fail on a taken port, it silently
    # binds elsewhere — which once made the tailscale0 rule below expose statd
    # instead. The ExecStartPost assertion in the module now catches that.
    litellmPort = 4711;
    litellmOpenFirewallTailscale = true;
    # OFF. It was on to read villager conversations and it never produced a
    # single one: litellm only dumps request/response bodies at DEBUG level,
    # so its journal carries nothing but access lines either way. The token
    # and truncation numbers that settled the villager tuning came from
    # llama-server's own log on DESK. Nothing is lost by leaving this off.
    litellmLogMessages = false;
    # No provider keys since 2026-09-30 (AINF-401): the only hosted aliases were
    # `akucraft-support` (DeepSeek, the bot's Discord-only /ask) and its
    # keyless Qwen "backup". With Discord disconnected nothing calls them.
    # To bring /ask back: a provider entry { envVar = "DEEPSEEK_KEY_DISCORD";
    # secret = "deepseekApiKeyDiscord"; } and a model { name = "akucraft-support";
    # model = "openai/deepseek-v4-flash"; apiBase = "https://api.deepseek.com/v1";
    # envVar = "DEEPSEEK_KEY_DISCORD"; } — the generic `openai/` prefix is
    # deliberate, see the version note in system/app/litellm.nix. Both
    # `deepseekApiKeyDiscord` and `deepseekApiKeyIngame` stay in secrets and are
    # worth REVOKING at the provider if /ask is not coming back.
    # mesa (D&D AI players, ~/Projects/mesa, 2026-12-07): own DeepSeek key "FoundryRol" at the provider,
    # so its spend is attributable and it can be revoked alone. mesa runs on this host and calls the gateway.
    litellmProviders = [ { envVar = "DEEPSEEK_KEY_MESA"; secret = mesaDeepseekKeySecret; } ];
    litellmModels = [
      # mesa AI players: closed JSON action schema, no tools. Generic `openai/` prefix on purpose (version note in litellm.nix).
      { name = "mesa-player"; model = "openai/deepseek-v4-flash"; apiBase = "https://api.deepseek.com/v1"; envVar = "DEEPSEEK_KEY_MESA"; }
      # Agent work (Hermes) on DESK's own GPU — Qwen3.8-27B, dense, sub-Q4.
      # Deliberately NOT in any fallback chain and NOT used by the villagers:
      # it is the slow, strong model, and mixing it into a latency path would
      # undo the whole reason gpt-oss:20b is the primary.
      #
      # 100.64.0.6 is the WAKE PROXY, not DESK directly — the opposite choice
      # from akucraft-villager above, and for the opposite reason. Waking a
      # desktop for two villager lines costs more in electricity than the API
      # call it saves; waking it for an agent run that will burn thousands of
      # tokens on the GPU is exactly what the proxy is for.
      { name = "local-agent";
        model = "openai/qwen3.8-agent";
        apiBase = "http://100.64.0.6:8090/v1";
        envVar = "";               # local server, no auth
        extra = {
          # THE important one, and it has to go through extra_body.
          #
          # Qwen3.8 thinks by default. Ollama's /v1 endpoint takes the standard
          # `reasoning_effort`, and "none" turns thinking off — verified against
          # Ollama DIRECTLY: the reasoning field comes back empty.
          #
          # But litellm 1.75.5 (what nixpkgs pins) DROPS reasoning_effort for a
          # generic `openai/` passthrough model. It is silently swallowed both
          # from litellm_params and from the client's own request — measured
          # 2026-09-01, the request reached Ollama without it and came back
          # finish_reason=length with EMPTY content and a full reasoning_content.
          # That is the GLM-4.6V-Flash failure recorded in DESK-config, again.
          #
          # 2026-11-28 (AINF-595, litellm 1.108.0 from pkgs-unstable), measured with this config
          # against a fake backend: with no client value the extra_body "none" still arrives
          # (1.86 too). But a client that SENDS reasoning_effort now wins over extra_body
          # ("low" reached the backend; on 1.86 "none" still won). So this is a default, no longer
          # a forced "thinking off": a consumer sending reasoning_effort can bring back the
          # empty-content / finish_reason=length failure above.
          #
          # extra_body is merged verbatim into the outgoing JSON, so it survives
          # a gateway that does not know the parameter. Baking it in the model
          # instead is NOT possible: Ollama's Modelfile TEMPLATE is a Go
          # template, while the thinking switch lives in the GGUF's Jinja
          # chat template, which a Modelfile cannot replace.
          extra_body = { reasoning_effort = "none"; };
          # Sampling: only what /v1 accepts. temperature/top_p match Qwen's
          # official non-thinking profile; top_k and min_p are unsupported on
          # this endpoint and live in the Modelfile on DESK instead.
          temperature = 0.7;
          top_p = 0.8;
          # WoL (up to 120s) + a cold load of ~12 GiB of weights + a dense-27B
          # generation. Nothing like the villagers' 10s, and it must not be:
          # this path is allowed to be slow, it is not allowed to fail over.
          timeout = 300;
          num_retries = 0;
        }; }
    ];
    # Was tuned for akucraft-bot's 60s ASK_TIMEOUT against a fallback chain
    # that no longer exists; local-agent sets its own num_retries = 0.
    litellmNumRetries = 1;

    # === Nginx Local Access (*.local.akunito.com via Tailscale — bypasses Cloudflare Access) ===
    nginxLocalEnable = true;
    nginxLocalListenAddress = "100.64.0.6"; # VPS Tailscale IP (must be IP, not hostname — nginx bind)
    # Pocket ID forward-auth (tinyauth, native services.tinyauth on 127.0.0.1:3013) for the vhosts
    # below that set forwardAuthGroups — plan + audit: docs/akunito/plans/local-forward-auth-expansion.md.
    # Separate instance from the NAS one (own Pocket ID client tinyauth-vps, own cookie name).
    nginxLocalTinyauth = {
      enable = true;
      clientId = secrets.tinyauthVpsPocketIdClientId;
      clientSecret = secrets.tinyauthVpsPocketIdClientSecret;
      # Aga since 2026-11-22 (AINF-565): she passes tinyauth only for vhosts whose ACL lists one of her
      # Pocket ID groups (babybuddy); every other gated vhost requires homelab-admins.
      whitelist = "${secrets.pocketIdAdminEmail},${secrets.pocketIdAgaEmail}";
      idpDomain = secrets.publicDomain;
    };
    nginxLocalServices = {
      grafana    = { port = 3002; };
      # Pocket ID instead of basic auth (Diego 2026-10-29; the two cannot be combined on one vhost). Grafana queries 127.0.0.1:9090 directly.
      prometheus = { port = 9090; forwardAuthGroups = [ "homelab-admins" ]; };
      # matrix/element local vhosts removed 2026-09-15 (stack archived)
      # miniflux  = { port = 8084; };  # archived 2026-10-23 (AINF-460/469): stack stopped, DB kept with allow_connections=false; re-enable with the stack
      # freshrss vhost removed 2026-10-29: nothing listens on 8084 (AINF-518 audit).
      # maxBodySize 0 (no nginx limit; PHP_UPLOAD_LIMIT governs): Nextcloud 34 (upgraded
      # 2026-10-22 from 30) hands the desktop client bigger upload chunks than the 10m nginx
      # default, so every chunk 00001 got 413 and 74 MB files were "too big to upload".
      nextcloud  = { port = 8089; maxBodySize = "0"; wellKnownDav = true; };
      pictures   = { port = 2283; maxBodySize = "4G"; };  # Immich (large photo/video uploads)
      # /metrics keeps Kuma's own basic auth only: Claude reads monitor_status from DESK with it.
      # /api/push/ = push monitors, auth is the random token in the path; NAS subtitle-check container heartbeat (AINF-516, 2026-11-08).
      status     = { port = 3009; forwardAuthGroups = [ "homelab-admins" ]; forwardAuthExempt = [ "= /metrics" "^~ /api/push/" ]; };
      farm       = { rootPath = "/run/nix-farm"; }; # build-farm index.json + public keys (AINF-505); read-only
      plane      = { port = 3003; };
      plane-dev  = { port = 3007; maxBodySize = "50M"; };  # isolated Plane dev/test clone (own pg/redis/mq/minio)
      portfolio  = { port = 3005; };
      # Linkwarden — self-hosted bookmarks, replacing Raindrop.io. maxBodySize
      # because it archives pages as PDF/screenshot and imports run as one
      # multipart upload (the Raindrop export is ~1300 bookmarks).
      links      = { port = 3011; maxBodySize = "256M"; };
      # Ryot — watched-movies/shows tracker (2026-11-09, AINF-544). Forward-auth is REQUIRED: Ryot's own OIDC gate is only the
      # login page — Caddy proxies /backend* unauthenticated, the backend ignores USERS_DISABLE_LOCAL_AUTH, registerUser lets the
      # caller pick role ADMIN and OIDC login trusts a client-supplied issuer id (Opus audit, v10.5.0 source). Exempt only the
      # Jellyfin Sink webhook (/_i/<int_ slug> -> /webhooks/integrations/*, slug = the secret). 70M = Ryot's import file cap.
      ryot       = { port = 3014; maxBodySize = "70M"; forwardAuthGroups = [ "homelab-admins" ]; forwardAuthExempt = [ "^~ /_i/" ]; };
      # Baby Buddy — the baby's feeds/diapers/sleep/growth tracker (AINF-565, 2026-11-22). Pocket ID through tinyauth (group
      # babybuddy = akunito + Aga) and REVERSE_PROXY_AUTH: Baby Buddy logs the request in as the Remote-User tinyauth answers
      # (Pocket ID preferred_username), so its users are named akunito / Aga. /api/ exempt: the native apps and the MCP use a
      # DRF token, and CustomRemoteUser ignores the header on /api/ (v2.11.0 middleware.py:108-111). Port 3015 is in
      # firewallLoopbackNginxOnlyPorts (only the nginx uid connects): anything else reaching it could claim any Remote-User.
      # /api/auth/ denied: DRF's password LoginView lives there and would bypass Pocket ID (Opus audit). The image's
      # migrate re-seeds admin/admin on EVERY start while zero superusers exist — keep both parents superuser.
      # /media/ denied: the image's inner nginx serves uploads straight from disk with no login (linuxserver v2.11.0-ls261
      # default.conf.sample, Opus audit 2026-11-22); uploads are also off (ALLOW_UPLOADS=False in the compose).
      babybuddy  = { port = 3015; forwardAuthGroups = [ "babybuddy" ]; forwardAuthExempt = [ "^~ /api/" ]; forwardAuthUserHeader = true; denyPaths = [ "^~ /media/" "^~ /api/auth/"
          # Each of these renders Settings.api_key(), which get_or_create()s a token for the PARENT's superuser account
          # — full API access that bypasses Pocket ID (AINF-566). Phones/MCP have their own accounts; settings change
          # through the Django shell (docs/akunito/infrastructure/services/babybuddy.md).
          "= /user/add-device/" "= /user/settings/" "^~ /api/profile" ];
        # Our own APK build for the phones (AINF-567), same Pocket ID gate; published by scripts/babybuddy/publish-apk.sh.
        gatedAliases."/android/" = "/var/www/babybuddy-android/";
        # Old /login/?next=… tabs showed the password form after a working Pocket ID login (AINF-569).
        ssoLoginPath = "/login/";
        # Link service of the app's "Login with Pocket ID" (AINF-572, system/app/babybuddy-link.nix, port 3016):
        # /android/link is gated and gets Remote-User; /android/redeem is ungated (the app has no Pocket ID session,
        # it proves itself with the PKCE verifier). Exact keys beat the "^~ /android/" alias.
        proxyLocations = {
          "= /android/link" = { port = 3016; uri = "/link"; gated = true; userHeader = true; };
          "= /android/redeem" = { port = 3016; uri = "/redeem";
            extraConfig = ''
              if ($request_method != POST) { return 405; }
              if ($http_accept ~ ".{256}") { return 400; }
              if ($content_type ~ ".{256}") { return 400; }
              client_max_body_size 1k;
            ''; };
        };
        # /api/ skips Pocket ID, so it carries the guards (AINF-566, image v2.11.0-ls261 = Pillow 12.3.0 with 62 OSV
        # advisories incl. critical JPEG heap overflows, DRF 3.18.1): no multipart (the token path for an image to
        # reach Pillow — phones and MCP send JSON; the other one, /admin/ NoteAdmin, is Pocket ID + superuser only),
        # small bodies, and no huge Accept/Content-Type (GHSA-33wh-fxxf-88vv: DRF negotiates before auth, ~19 s CPU per
        # request; Django parses Content-Type with the same quoted-value code before auth). Since 2.11.0-aku9 (AINF-575,
        # phase 7 of AINF-578) our image runs Pillow 13.0.0 + DRF 3.18.3, and the guards STAY on purpose: the multipart 415
        # is the only thing keeping image uploads off /api/ (ALLOW_UPLOADS only covers the web forms; the API serializers
        # take Child.picture and Note.image), the header/body caps cost no client anything (phones/MCP send short JSON),
        # and a manual rollback to aku8 or older brings Pillow 12.3.0 / DRF 3.18.1 back.
        forwardAuthExemptExtraConfig = ''
          if ($content_type ~* "multipart") { return 415; }
          if ($http_accept ~ ".{256}") { return 400; }
          if ($content_type ~ ".{256}") { return 400; }
          client_max_body_size 64k;
        ''; };
      # /admin denied here on purpose: the Vaultwarden admin panel is guarded
      # only by ADMIN_TOKEN, so it must stay behind Cloudflare Access on the
      # public host rather than be open to every group:family tailnet device.
      # maxBodySize: this vhost is now the path every native Bitwarden client
      # uses, and it inherited NixOS's default client_max_body_size of 10m, so
      # attachments above that failed with 413. Bitwarden caps attachments at
      # 100 MB, so 128M clears it with headroom.
      vault      = { port = 8222; maxBodySize = "128M"; denyPaths = [ "/admin" ]; };
      # unifi, emulators and calibre left for the NAS on 2026-09-30 (AINF-401):
      # their .local names are proxy hosts in the NAS's NPM now, and resolve to
      # 100.64.0.1 through the pfSense override that carries jellyfin.local.
      # /api/v1/ open for the n8n MCP (X-N8N-API-KEY); webhooks use the public n8n.akunito.com (WEBHOOK_URL), not this vhost.
      n8n        = { port = 5678; forwardAuthGroups = [ "homelab-admins" ]; forwardAuthExempt = [ "^~ /api/v1/" ]; };
      # Aion 2 guides — Astro/Starlight site built from github.com/akunito/aion2-guides.
      # The built copy left this repo on 2026-12-07 (docs/aion2-site/ removed and
      # .gitignored): to re-enable, point root at a build outside the repo. Two
      # ways in from one root: this vhost serves it at
      # https://aion2.local.akunito.com/ over Tailscale, and publicPort adds a
      # plain-HTTP loopback vhost on 127.0.0.1:8095 that the remotely-managed
      # Cloudflare Tunnel uses as the origin for the public hostname
      # aion2.akunito.com (service type HTTP, http://localhost:8095). Unlike
      # docs/guides this directory is NOT git-crypt encrypted — the site is
      # meant to be public.
      # Disabled 2026-10-29 (Diego): public aion2.akunito.com retired, local one on demand — uncomment to re-enable (re-add the tunnel hostname only if it should be public again).
      # aion2      = { root = ../docs/aion2-site; publicPort = 8095; };
      # babydocs — research and living documentation about the baby, from the
      # private repo github.com/akunito/babydocs. NOT served from the nix store:
      # both parents write to it from different machines all week, and a page
      # must not cost a VPS rebuild. system/app/babydocs-site.nix pulls, builds
      # and swaps /var/www/baby every 5 minutes. Tailscale only, never public —
      # it carries clinical material.
      baby       = { rootPath = "/var/www/baby/current"; };
      home       = { rootPath = "/var/www/home/current"; };
      # openclaw vhost removed 2026-10-29: retired, nothing listens on 18789.
      finance    = { port = 8190; maxBodySize = "50M"; };
      # Gitea web UI; maxBodySize for LFS / large pushes over HTTPS.
      gitea      = { port = 3012; maxBodySize = "1G"; };
      # akucraft-map (BlueMap behind akucraft-web) archived 2026-09-30 with the
      # survival world: NAS gameservers/akucraft-archive (AINF-401).
    } // priv.nginxLocalServices;

    # === Monitoring Stack (Phase 2d — ENABLED) ===
    grafanaEnable = true;
    grafanaLocalSslEnable = false; # No /mnt/shared-certs/ on VPS — use Cloudflare Tunnel for HTTPS
    grafanaOauthClientId = secrets.grafanaOauthClientId;         # Pocket ID OIDC (auth.akunito.com)
    grafanaOauthClientSecret = secrets.grafanaOauthClientSecret;
    grafanaOauthAdminGroup = "homelab-admins";                    # AINF-603: Pocket ID group → Grafana org Admin (Diego); other OAuth logins Viewer
    grafanaSecretKey = secrets.grafanaSecretKey; # 26.05: security.secret_key lost its default; keep the value grafana.db was encrypted with (the old NixOS default, quoted in the 26.05 release notes) or run grafana-secretkey-rotation-tool first
    # AINF-473: TSDB is 11 GB at steady state (blocks ~670-840 MB per 6.75 d ≈ 110 MB/day, oldest = 90 d);
    # the cap only bites if series count roughly doubles (e.g. a cardinality bug).
    prometheusRetentionSize = "20GB";
    financeUser = secrets.financeUser; # Flask app auth for finance-tagger
    financePassword = secrets.financePassword; # Flask app auth for finance-tagger
    # Disable standalone node exporter — grafana.nix runs its own on port 9091
    prometheusExporterEnable = false;
    prometheusExporterCadvisorEnable = true;
    prometheusCadvisorDockerSocket = "unix:///run/user/1000/docker.sock";  # Rootless Docker
    prometheusCadvisorContainerdSocket = "/run/user/1000/docker/containerd/containerd.sock";

    # Domain settings (passed to grafana.nix for nginx virtual hosts)
    wildcardLocal = secrets.wildcardLocal;
    publicDomain = secrets.publicDomain;
    grafanaAlertsFrom = secrets.grafanaAlertsFrom;
    notificationToEmail = secrets.alertEmail;
    grafanaTelegramBotToken = secrets.grafanaTelegramBotToken or "";
    grafanaTelegramChatId = secrets.grafanaTelegramChatId or "";
    # Forum topics of the Infra Alerts group (AINF-368)
    infraTelegramDeploysThreadId = secrets.infraTelegramDeploysThreadId or "";
    infraTelegramAlertsThreadId = secrets.infraTelegramAlertsThreadId or "";
    infraTelegramWeeklyThreadId = secrets.infraTelegramWeeklyThreadId or "";
    prometheusHostHealthEnable = true; # docker rootless up + failed system/user units -> host_health.prom
    infraNotifyEnable = true; infraNodeName = "vps"; infraBotUrl = "http://100.64.0.6:8765";
    # Claude Code state sync hub: ~/claude-sync (state.git + sessions/), keys pinned to claude-sync-shell
    claudeSyncHubEnable = true;
    claudeSyncHubKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBsXshV7sAnq6Oie5qH9Ml/PrybPL9uKg2hvu/itMK9z claude-sync@DESK"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMGggbIOnf1GmOsXM67PZRYLP4DrItISJyz0c1YQI5hi claude-sync@LAPTOP_X13"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA4lbPj8VBtb0rljjdGrl/vJZfFsKhMz4VX+X2Ul2PHz claude-sync@DESK_W11"
    ];
    # babydocs + homedocs: baby./home.local.akunito.com, rebuilt from git every 5
    # minutes so that neither of us needs an account on this host to publish a page.
    # Each repo needs its OWN read-only deploy key on GitHub (they must be globally
    # unique); the git-crypt key file is shared. See the service doc.
    docsSites = {
      babydocs = {
        repo = "git@github.com:akunito/babydocs.git";
        webroot = "/var/www/baby";
        # private/ is never published and sits under its own git-crypt key, which this host
        # does not have (babydocs LESSONS L58/L59): only journal/ must decrypt here.
        encryptedDirs = [ "journal" ];
      };
      homedocs = {
        repo = "git@github.com:akunito/homedocs.git";
        webroot = "/var/www/home";
        encryptedDirs = [ "private" ];
        # same key, verified to unlock both
        cryptKey = "/etc/secrets/babydocs-git-crypt";
      };
    };
    infraBotEnable = true; # the Infra Alerts bot lives here (relay for secrets-free nodes + /status commands)
    infraRestartEnable = true; # /restart docker-rootless here
    infraRestartSshTargets = { nas = "akunito@100.64.0.1"; }; # /restart on the NAS over BatchMode ssh (that key runs only listed commands there: vps-ssh-gate.nix)
    # /svc list|start|stop — on-demand stacks on the NAS (its nasOnDemandDockerProjects),
    # driven through `nas-svc` over the same ssh path. The names are repeated here
    # because the bot must know them while the NAS is asleep.
    infraOnDemandSshTarget = "akunito@100.64.0.1";
    infraOnDemandNode = "nas";
    infraAiHost = "100.64.0.1";   # /ai in the infra bot (NAS 3090 presets)
    infraOnDemandServices = [ "calibre" "romm" "unifi" "akucraft-survival" "akucraft-solo" "akucraft-creative" "akucraft-staging" ];
    # Their containers: kept out of "N stopped" in /status for the ~5 min a
    # taken-down stack lingers in cAdvisor's container_last_seen.
    infraOnDemandContainers = [ "calibre-web-automated" "romm" "romm-db" "unifi-app" "unifi-db" "minecraft" "minecraft-solo" "minecraft-creative" "mc-mca-staging" ];
    infraOnDemandAliases = { emulators = "romm"; };
    # RomM only logs in on its public host: its OIDC redirect is bound to it. UniFi has no public host.
    infraOnDemandLinks = {
      calibre = "https://calibre.${secrets.publicDomain}";
      romm = "https://emulators.${secrets.publicDomain}";
      unifi = "https://unifi.${secrets.localDomain}";
    };
    infraOnDemandStopConfirm = [ "akucraft-survival" "akucraft-solo" "akucraft-creative" "akucraft-staging" ];
    infraTelegramAdminUserIds = secrets.infraTelegramAdminUserIds or "";
    healthchecksPingUrl = secrets.healthchecksVpsPingUrl or ""; # dead-man's switch (F5)

    # Remote targets for Prometheus scraping (over the tailnet)
    # NAS: node-exporter (9100) + cadvisor (8081) on rootless Docker
    # Laptops use Tailscale IPs (roaming — not always on LAN)
    prometheusRemoteTargets = [
      # role: always_on -> HostDown alerts (NAS muted 23:00-16:05 while asleep); roaming -> no HostDown
      { name = "nas"; host = "100.64.0.1"; nodePort = 9100; cadvisorPort = 8081; role = "always_on"; }  # tailnet address: the LAN IP goes through pfSense as a subnet router and drops scrapes
      { name = "desk"; host = "nixosaku"; nodePort = 9100; cadvisorPort = null; }  # Tailscale hostname (workstation VLAN not routed over tailnet)
      # Workstations that are off most of the time (AINF-463): 5 s timeout (node_exporter answers in <0.1 s over the
      # tailnet), slower intervals; 30 s keeps Grafana's 60 s $__rate_interval at 2 samples for the two in daily use.
      # onlineGate: not dialed at all while tailscale shows them offline (prometheusOnlineGateEnable). x13 stays
      # static — NasWorkstationBackupStale averages its up over 24 h.
      { name = "desk_a"; host = "nixosagadesk"; nodePort = 9100; cadvisorPort = null; scrapeInterval = "60s"; scrapeTimeout = "5s"; onlineGate = true; }  # Aga's desktop, Tailscale 100.64.0.11
      { name = "x13"; host = "nixosx13aku"; nodePort = 9100; cadvisorPort = null; scrapeInterval = "30s"; scrapeTimeout = "5s"; }  # Tailscale hostname (roaming)
      { name = "laptop_a"; host = "nixosaga"; nodePort = 9100; cadvisorPort = null; scrapeInterval = "60s"; scrapeTimeout = "5s"; onlineGate = true; }  # Tailscale hostname (roaming)
      { name = "laptop_yoga"; host = "nixosyogaaga"; nodePort = 9100; cadvisorPort = null; scrapeInterval = "30s"; scrapeTimeout = "5s"; onlineGate = true; }  # Tailscale 100.64.0.16 (roaming)
    ];
    prometheusOnlineGateEnable = true;

    # Application metrics (local VPS databases only — LXC_database decommissioned)
    prometheusAppTargets = [
      # VPS local database exporters
      { name = "postgresql"; host = "127.0.0.1"; port = 9187; }
      { name = "mariadb";    host = "127.0.0.1"; port = 9104; }
      { name = "redis";      host = "127.0.0.1"; port = 9121; }
      # synapse metrics target removed 2026-09-15 (Matrix stack archived; rules in grafana.nix stay inert)
      # miniflux removed 2026-09-11: decommissioned ~Apr 2026, the probe fired its TargetDown alert forever
      # NAS targets use the tailnet address, not the pfSense-routed LAN IP — node = nas so they are muted while it sleeps
    ] ++ priv.prometheusAppTargets ++ [ # AINF-644 P2: in place (scrape config order)
      # NAS RTX 3090 (nvidia_gpu_exporter, runs nvidia-smi per scrape: 30s is plenty)
      { name = "nvidia_gpu"; host = "100.64.0.1";     port = 9835; node = "nas"; scrapeInterval = "30s"; scrapeTimeout = "20s"; }
    ];

    # Blackbox exporter (HTTP probes for public services)
    prometheusBlackboxEnable = true;
    prometheusBlackboxHttpTargets = [
      { name = "plane"; url = "https://plane.${secrets.publicDomain}"; }
      { name = "portfolio"; url = "https://${secrets.publicDomain}"; }
      { name = "leftyworkout_test"; url = "https://leftyworkout-test.${secrets.publicDomain}"; }
      { name = "grafana"; url = "https://grafana.${secrets.publicDomain}"; }
      # matrix/element probes removed 2026-09-15 (stack archived; Cloudflare tunnel hostnames now answer with an origin error)
      { name = "headscale"; url = "https://${secrets.headscaleDomain}"; }
      { name = "status"; url = "https://status.${secrets.publicDomain}"; }
      # tinyauth-vps down = every gated *.local vhost answers 500 (AINF-518); through nginx so the vhost + cert count too
      { name = "tinyauth_vps"; url = "https://tinyauth-vps.local.${secrets.publicDomain}/api/healthz"; }
    ];
    prometheusBlackboxIcmpTargets = [
      { name = "pfsense"; host = "192.168.8.1"; }
      { name = "truenas"; host = "192.168.20.200"; node = "nas"; }  # muted while the NAS sleeps
      { name = "wan"; host = "1.1.1.1"; }
      { name = "wireguard_tunnel"; host = "172.26.5.1"; }     # pfSense end of the WireGuard tunnel (was the VPS's own wg0 address = always green; 2026-10-29)
      { name = "switch_usw_aggr"; host = "192.168.8.180"; }   # UniFi Aggregation Switch
      { name = "switch_usw_24"; host = "192.168.8.181"; }     # UniFi 24-port Switch
      { name = "lan_wifi"; host = "192.168.8.2"; }            # LAN WiFi AP
      # guest_wifi (192.168.9.2) removed 2026-09-11: AP is offline for good, probe was a permanent critical
    ];

    # === OpenClaw Sanitizers (CSV + memory file injection stripping) ===
    openclawSanitizersEnable = false;   # 2026-09-15: OpenClaw retired (no containers left); timers were failing daily. Modules kept for reinstatement.

    # === OpenClaw Matrix Bridge (E2E encrypted Matrix channels + Telegram fallback) ===
    openclawMatrixBridgeEnable = false;  # 2026-09-15: retired with OpenClaw (units were already inactive)

    # === Docker Services (Phase 3B — service migration) ===
    homelabDockerEnable = true;
    homelabDockerStacks = [
      # critical: post-deploy-check fails (rollback) when a service of the stack has no running container after a switch,
      # if it ran before; the other stacks are a warn
      { name = "portfolio"; path = "portfolio"; critical = true; }
      { name = "plane"; path = "plane"; critical = true; }
      # matrix (synapse + element-web + matrix-redis) ARCHIVED 2026-09-15: not used; `docker compose down`
      # run by hand (bind-mounted data + matrix_redis-data volume + pg db "matrix" kept). Re-add to reinstate.
      { name = "nextcloud"; path = "nextcloud"; }
      # syncthing RETIRED 2026-10-01: phones moved to Immich/Nextcloud (last device seen
      # 2026-07-29, last file 2026-07-11). `docker compose down` by hand; ~/.homelab/syncthing
      # (config, device keys) kept. Synced data lives in Nextcloud's data dirs and stays.
      { name = "uptime-kuma"; path = "uptime-kuma"; }
      # unifi, romm, calibre: moved to the NAS as on-demand stacks 2026-09-30
      # (AINF-401) — `nas-svc` there, /svc in the infra bot here.
      { name = "n8n"; path = "n8n"; }
      { name = "immich"; path = "immich"; }
      { name = "pocket-id"; path = "pocket-id"; }
    ] ++ priv.homelabDockerStacks ++ [ # AINF-644 P2: in place (stack order)
      # Foundry VTT (D&D, ~/Projects/dnd): 127.0.0.1:3019, public only through the Cloudflare tunnel + Access (Pocket ID); no nginx-local vhost.
      { name = "foundry"; path = "foundry"; }
    ];

    # ============================================================================
    # NATIVE POSTFIX RELAY (Phase 3 — via SMTP2GO, replaces LXC_mailer dependency)
    # ============================================================================
    postfixRelayEnable = true;
    postfixRelaySmtpUser = secrets.smtp2goUser;
    postfixRelaySmtpPassword = secrets.smtp2goPassword;
    # AINF-493: containers arrive as 127.0.0.1 (never as the public IP — the two 159.195.32.28 connects
    # in 7 days were the audit's own probes), so no extra trusted network; these are the senders the
    # containers legitimately use (Plane invites/notifications, Pocket ID, Immich shares), measured in
    # postfix's journal 2026-10-16..23.
    postfixRelayExtraNetworks = [ ];
    postfixRelayContainerSenders = [ "plane@${secrets.publicDomain}" "auth@${secrets.publicDomain}" "pictures@${secrets.publicDomain}" ];

    # ============================================================================
    # EMAIL NOTIFICATIONS (Phase 3 — local Postfix relay)
    # ============================================================================
    notificationOnFailureEnable = true;
    notificationTelegramOnFailureEnable = true; # Send Telegram alerts on service failure (via @infra_alerts_aku_bot)
    smtpRelayHost = "127.0.0.2:25"; # Grafana + Alertmanager: host-only loopback alias trusted by postfix (AINF-493)
    notificationSmtpHost = "127.0.0.2"; # msmtp (OnFailure mails) idem
    notificationSmtpPort = 25;
    notificationSmtpAuth = false;
    notificationSmtpTls = false;
    notificationFromEmail = secrets.notificationFrom;

    # ============================================================================
    # RESTIC BACKUP TO TRUENAS (Phase 3f — via Tailscale SFTP)
    # ============================================================================
    # Repos: databases (19:00), services (19:30), nextcloud (20:00), immich (21:00), all daily
    # Window: 19:00-22:00 (NAS sleeps 23:00-16:00)
    # Target: NAS via Tailscale hostname (nas-aku), all under extpool/vps-backups.
    # The libraries job (RomM + Calibre, Sun 20:30) went away with the libraries
    # themselves on 2026-09-30 (AINF-401).
    vpsResticBackupEnable = true;
    vpsResticTarget = "100.64.0.1";        # NAS tailnet IP: no DNS in the backup path (akunito's known_hosts already has it)
    vpsResticTargetUser = "akunito";  # NixOS NAS uses akunito (no truenas_admin user)
    # AINF-473: weekly left up to 7 days of photos/files unprotected. Measured 2026-10-11/18 runs:
    # nextcloud 4-5 s + prune (~40 s), +2 MiB stored/week; immich 11-14 s + pg_dumpall 15 s + prune (~55 s),
    # +166-222 MiB stored/week (new photos + the 590 MB dump's changed chunks). Daily fits the 16-23 window.
    vpsResticNextcloudSchedule = "*-*-* 20:00:00";
    vpsResticImmichSchedule = "*-*-* 21:00:00";
    # Restic repo passwords (from git-crypt secrets/domains.nix). Deployed to
    # /etc/secrets/restic-* by restic-backup-vps.nix so they survive
    # reboots/redeploys — previously placed by hand and silently vanished,
    # breaking the scheduled backups (nextcloud, 2026-07).
    resticDatabasesPassword = secrets.resticDatabasesPassword;
    resticServicesPassword = secrets.resticServicesPassword;
    resticNextcloudPassword = secrets.resticNextcloudPassword;
    resticImmichPassword = secrets.resticImmichPassword;

    # === Backup Monitoring (pfSense config + NAS restic repos) ===
    prometheusPfsenseBackupEnable = true;
    prometheusPfsensePfStatsEnable = true;
    prometheusNasBackupEnable = true;
    # The NAS is addressed by its TAILNET address, not 192.168.20.200: the LAN IP
    # is only reachable through pfSense as a subnet router, and that extra hop
    # drops ~10% of TCP connects from here (measured 2026-09-18: 18/20 vs 20/20).
    # Every "ssh: connect to host 192.168.20.200 port 22: Connection refused" in
    # prometheus-nas-backup and nas-backup-* came from that path, not from the NAS.
    prometheusNasBackupHost = "100.64.0.1";

    # === NAS Offsite Backup (VPS pulls Docker data + configs daily) ===
    nasResticBackupEnable = true;
    nasResticBackupHost = "100.64.0.1";  # same reason as prometheusNasBackupHost above
    # The AkuCraft worlds get their own repo (2026-09-18). They used to ride
    # along in the configs job, 9.4 GB of world data in a tree of compose files,
    # and without level.dat / playerdata / skinrestorer because a rootless
    # container owns those — a backup that could not have been restored. Depends
    # on nasBackupAclPaths being deployed on the NAS first.
    nasResticBackupAkucraftEnable = true;
    resticAkucraftPassword = secrets.resticAkucraftPassword or "";
  } // priv.systemSettings;

  userSettings = base.userSettings // {
    homeStateVersion = "25.11";
  };
}
