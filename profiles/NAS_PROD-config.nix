# NAS_PROD Profile Configuration
# NixOS replacement for TrueNAS SCALE on the storage server
# Hardware: B550 AORUS ELITE V2, Ryzen 5 5600G, 62GB RAM
# Storage: ssdpool (1x Samsung 870 QVO 4TB SATA, encrypted; single disk since 2026-10-14, AINF-406), extpool (4TB NVMe PCIe)
# Network: 2x10GbE LACP bond (VLAN 100), 2.5GbE LAN fallback

let
  secrets = import ../secrets/domains.nix;
in
{
  useRustOverlay = false;

  systemSettings = {
    hostname = "nas-aku";
    giteaClientEnable = true; # AINF-505: Gitea host keys in known_hosts (origin = Gitea)
    profile = "homelab";
    envProfile = "NAS_PROD";
    installCommand = "$HOME/.dotfiles/install.sh $HOME/.dotfiles NAS_PROD -s -u";
    # The 3090 is the only GPU anything here configures. The 5600G iGPU needs no
    # settings: amdgpu binds by modalias and keeps renderD128 for Jellyfin, because
    # nvidia.nix keeps nvidia_drm unloaded (no second /dev/dri node).
    gpuType = "nvidia";
    nvidiaPersistencedEnable = true;
    nvidiaPowerManagementEnable = true;   # nightly S3 23:00 -> 16:00
    nvidiaContainerToolkitEnable = true;  # AI stacks (llama.cpp / vLLM / whisper) in rootless + rootful docker
    nvidiaPowerLimitWatts = 300;          # ESTIMATE, not measured. Stock cap: read "Default Power Limit" in `nvidia-smi -q -d POWER`; re-tune from measured tok/s per W.
    nvidiaGpuExporterEnable = true;       # :9835, scraped by VPS Prometheus over tailscale0
    # AINF-405: kernel + nvidia kmod + zfs kmod move only by hand (upgrade path in
    # docs/akunito/infrastructure/services/nas.md). 6.12 LTS = what NixOS 25.11 already
    # boots here (same drv, no reboot). Fallback 6_18 (LTS, EOL 2028-12): zfs 2.4.2 + nvidia-open 580.142
    # for 6.18.37 are on cache.nixos.org (checked 2026-10-22). 7_1 = zfs 2.4.2 broken.
    kernelSeries = "6_12";
    nvidiaDriverSeries = "580";
    nvidiaDriverChannel = "legacy_580"; # 26.05: production moved to 595.71.05; legacy_580 = 580.178.04 keeps the series pin (was 580.142 on 25.11 — kmod rebuild + reboot, not a series change)
    zfsSeries = "2.4";            # boot.zfs.package = zfs_unstable in nas-services.nix (openzfs#17659)
    # AINF-403: the 3090's own "off" mode leaves a white LED lit (measured 2026-10-02); direct
    # black turns everything off but is volatile, hence rgb-off re-runs at boot + resume.
    # IT5702 (RGB Fusion 2) has no Off mode → static black. Front power LED is on F_PANEL.
    rgbOffOpenrgbArgs = [ "-d" "RTX 3090" "-m" "direct" "-c" "000000" "-d" "B550" "-m" "static" "-c" "000000" ];
    # AINF-454: ata6 (port 5 of the chipset AHCI 02:00.1, B550 AORUS ELITE V2) is the only port
    # whose SControl reads 0 after S3 -> "failed to resume link" on every resume; nothing is
    # cabled there (sda = ata2). Hidden from libata. Unmask (0x3f) before cabling a disk to it.
    nasAhciMaskPortMap = "0000:02:00.1=0x1f";

    # === llama.cpp on the 3090, on-demand (0 VRAM idle) ===
    # Models come from the presets below (router mode). Port 8090 on tailscale0 only;
    # the backend never unloads on idle (2026-10-14), only before S3.
    # Plan: docs/akunito/plans/nas-3090-ai-presets.md
    llamaServerEnable = true;
    llamaServerIdleTimeout = "infinity";  # never unload on idle (Diego, 2026-10-14): measured 7.5 W unloaded vs 7.6 W loaded at P8 (30 s avg), 0.04 % CPU, 414 MB RAM — unloading buys nothing while nothing else wants the card. Still stops before S3 (Conflicts=sleep.target); the preset manager (F1) will unload on a preset change
    llamaServerBackend = "docker-cuda";   # MEASURED 2026-10-13: Vulkan/NVIDIA ICD 48 pp / 36 tg tok/s; CUDA image 1326 pp / 40 tg, load 10 s
    llamaServerCtxSize = 131072;          # single-model default; in router mode each preset sets its own ctx
    llamaServerParallelSlots = 1;         # Claude Code / OpenCode are one stream; a second client queues
    llamaServerExtraArgs = [ "--jinja" "--temp" "1.0" "--top-p" "0.95" "--top-k" "20" "--min-p" "0.0" "-fa" "on" ];   # sampling defaults; -fa on is what q8_0/q4_0 KV needs. KV type: llamaServerKvType
    llamaServerKvType = "q8_0";            # q8_0 KV halves the cache (needs -fa on); near-lossless. Presets override it (ai-presets.nix)
    llamaServerVramBusyBytes = 2147483648; # > 2 GiB used by someone else = the card is busy; the presets take most of its 24 GB

    # NAS 3090 preset manager (system/app/ai-presets.nix): `ai preset set NAME`,
    # Waybar custom/nas-llm + rofi on DESK. Presets + their measurements: lib/nas-ai-presets.nix.
    aiPresetsEnable = true;
    # Whisper English subtitles (2026-11-12): a subtitle-check container queues videos still without English subs after 48 h into its work dir;
    # system/app/whisper-subs.nix runs them hourly 17-23 h (on demand any time), deferring to any model on the 3090. Plan: docs/akunito/plans/nas-whisper-subs.md.
    whisperSubsEnable = true;
    whisperSubsQueueDir = "/mnt/ssdpool/docker/mediarr/subguard/whisper";
    whisperSubsMediaRoot = "/mnt/ssdpool/media/Media";
    whisperSubsContainerPrefix = "/data/";
    whisperSubsHostPrefix = "/mnt/ssdpool/media/";
    # Router mode (2026-10-14, Diego: verified first, then migrate): the model
    # is the request's `model` name (= aiPresets names); clients and the
    # Waybar widget switch the 3090 by naming a preset. Measured
    # eviction under --models-max 1 in llama-server.nix's comment.
    llamaServerRouter = true;
    aiPresets = import ../lib/nas-ai-presets.nix;   # also read by lib/opencode-nas-provider.nix (AINF-659)

    # ============================================================================
    # HEADLESS SERVER — disable GUI/desktop features
    # ============================================================================
    fonts = [ ];
    grafanaEnable = false;
    gpuMonitoringEnable = false;
    kernelModules = [ ];
    fuseAllowOther = false;
    pkiCertificates = [ ];
    polkitEnable = false;
    sddmEnable = false;
    greetdEnable = false;
    servicePrinting = false;
    networkPrinters = false;

    # ============================================================================
    # POWER MANAGEMENT — S3 suspend/wake schedule
    # ============================================================================
    # TLP/power-profiles disabled — custom S3 sleep via systemd timers
    TLP_ENABLE = false;
    powerManagement_ENABLE = false;
    power-profiles-daemon_ENABLE = false;
    # S3 suspend at 23:00, RTC wake at 16:00 — configured in NAS-specific module
    # (see system/app/nas-services.nix suspend/resume services)
    powerKey = "suspend"; # Physical power button triggers S3 sleep (same as TrueNAS did)

    # ============================================================================
    # NETWORK — LACP bond + VLAN 100 + LAN fallback
    # ============================================================================
    useNetworkd = true;
    networkManager = false;
    # AINF-450: pfSense unbound only. VLAN 100 leg first, LAN leg (enp6s0) when the
    # bond is down. resolved is on deliberately (networkd pulled it in anyway, and
    # the tailnet delegate below needs it).
    resolvedEnable = true;
    nameServers = [ "192.168.20.1" "192.168.8.1" ];
    dnsSearchDomains = [ secrets.wildcardLocal ]; # tailnet search lives on the delegate below
    nasLanInterfaceMac = "10:ff:e0:02:ad:9a"; # RTL8125 2.5GbE LAN leg
    wifiPowerSave = false;

    # AINF-451: 100M/14d kept 1 boot (2026-10-20…22). Measured 2026-10-22: ~72 MB/day on disk
    # (9 × 8 MiB files on 10-21, export 63 MB/day); 72 MB × 60 d = 4.3G → 5G. 273G free on /.
    journaldMaxUse = "5G";
    journaldMaxRetentionSec = "60day";
    journaldMaxFileSec = "1day"; # daily files, so the 60-day vacuum drops one day at a time
    journaldKeepFree = "20G";    # 124 GB of GGUFs share this 457G root disk

    # LACP Bond (2x Intel X520 10GbE SFP+)
    # Note: VLAN 100 is tagged at the switch, not on the host.
    # Bond0 gets 192.168.20.200 directly (same as TrueNAS config).
    networkBondingEnable = true;
    networkBondingMode = "802.3ad";
    networkBondingInterfaces = [ "tengbe0" "tengbe1" ];
    networkBondingInterfaceMacs = { tengbe0 = "90:e2:ba:86:a2:a0"; tengbe1 = "90:e2:ba:86:a2:a1"; }; # X520 ports
    networkBondingDhcp = false;
    networkBondingLacpRate = "slow"; # TODO: switch to "fast" after confirming Unifi switch LAG is in fast mode
    networkBondingRingBufferSize = 8192; # Max for Intel X520 — prevents rx_missed_errors (NIC-001 from TrueNAS audit)
    networkBondingXmitHashPolicy = "layer3+4";
    networkBondingStaticIp = {
      address = "192.168.20.200/24";
      gateway = "192.168.20.1";
    };

    # Firewall
    firewall = true;
    # Per-interface firewall (Opus design + audit 2026-10-26). nixos-fw counters over 10 h showed NEW non-tailnet traffic only on
    # 22, 2049 and 5055. tailscale0 is NOT narrowed here: it is in trustedInterfaces (tailscale.nix) and tailscaled's ts-input
    # ACCEPTs it before nixos-fw; per-peer limits live in the Headscale ACLs. *.local resolves to 100.64.0.1, so LAN TVs/phones
    # without tailscale arrive on tailscale0 too (pfSense outbound NAT "LAN to Tailscale" → 100.64.0.7). NPM/cloudflared
    # (rootless, slirp4netns) reach 192.168.20.200:<port> over lo, always accepted. NFS is v4-only (vers3=n): no rpcbind/statd.
    # Root-docker published ports are DNAT→FORWARD and never touch these lists: see dockerFirewall* below.
    allowedTCPPorts = [ 22 ]; # every interface: key-only sshd, no public path; survives an onboard-NIC rename (enp10s0→enp6s0 2026-10-22) with tailscaled down
    allowedUDPPorts = [ ];
    firewallInterfaces = {
      bond0.allowedTCPPorts = [ 2049 ]; # NFSv4 for DESK 192.168.20.96 (VLAN leg); every other client mounts 100.64.0.1
    };
    firewallLogRefusedEnable = true; # temporary: catch consumers the counters missed; set false after 2026-11-09
    dockerFirewallEnable = true;
    dockerFirewallExternalInterfaces = [ "bond0" "enp+" ]; # enp+ = the onboard NIC under whatever PCI name it gets; tailscale0 deliberately absent
    nixStoreSourceSweepEnable = true; # 5 decrypted repo copies (*-source with secrets/domains.nix) were in this store on 2026-11-03 (AINF-503)
    dockerFirewallAllowedPorts = [ ]; # none: loopback-only services publish on 127.0.0.1 since 2026-10-30; NPM reaches them via 10.0.2.2 (needs dockerRootlessHostLoopback)
    dockerRootlessHostLoopback = true; # load-bearing: NPM → 10.0.2.2:<port> for the loopback-only services

    # ============================================================================
    # NAS SERVICES — ZFS, SMART, NFS tuning, S3 sleep, Docker auto-start
    # ============================================================================
    nasServicesEnable = true;
    prometheusHostHealthEnable = true; # docker rootful/rootless up + failed units -> host_health.prom (AINF-368)
    sshUnknownKeyAlertEnable = true; # AINF-622: alert on a login by a key not declared in this profile (identity, any source)
    infraNotifyEnable = true; infraNodeName = "nas"; infraBotUrl = "http://100.64.0.6:8765"; # deploy announcements (AINF-368)
    infraRestartEnable = true; # bot's /restart docker-rootless|docker-rootful via ssh + sudo -n (AINF-368 F4)
    # Infra Alerts bot identity for infra-notify (direct Telegram transport; relay is the fallback)
    grafanaTelegramBotToken = secrets.grafanaTelegramBotToken or "";
    grafanaTelegramChatId = secrets.grafanaTelegramChatId or "";
    infraTelegramDeploysThreadId = secrets.infraTelegramDeploysThreadId or "";
    nasZfsPools = [ "ssdpool" "extpool" ];
    initrdSystemdEnable = true;
    # LUKS unlock over SSH in the initrd, LAN only (AINF-514): `ssh <host>-unlock` from DESK/X13 (ssh-hosts.nix), via the
    # pfSense subnet route when away. enp6s0 RTL8125B; address outside the Kea pool (.180-.240) and the static maps.
    initrdSshUnlockEnable = true;
    initrdSshUnlockMac = "10:ff:e0:02:ad:9a";
    initrdSshUnlockAddress = "192.168.8.110/24";
    initrdSshUnlockGateway = "192.168.8.1";
    initrdSshUnlockKernelModules = [ "r8169" "realtek" ];
    initrdSshUnlockAuthorizedKeys = [ # Diego's DESK + X13 keys only (no service / DESK_W11 keys)
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB4U8/5LIOEY8OtJhIej2dqWvBQeYXIqVQc6/wD/aAon owner@example.com"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAwUXqQXLaKW/WjsZ95fjHKU7sIhNEeqW685TbsrePiK owner@example.com"
    ];        # AINF-510 (2026-10-25): systemd stage 1, passphrase at the physical console; one LUKS device (cryptroot), zfs pools import in stage 2
    nasZfsImportSkipUdevSettle = true; # AINF-454: settle 3.84 s at boot; disks are enumerated long before (initrd waits for the LUKS passphrase)
    nasZfsArcMaxBytes = 17179869184;   # 16 GiB (2026-10-16): c_max was 61 GiB uncapped while ARC sat at 14 GiB; leaves room for llama-server's prompt cache (--cache-ram) in RAM
    # Every dataset nixos-generate-config puts in fstab (keep in sync with `zfs list`)
    nasZfsMountPoints = [
      "/mnt/ssdpool"
      "/mnt/ssdpool/docker"
      "/mnt/ssdpool/media"
      "/mnt/ssdpool/vps-backups"
      "/mnt/ssdpool/workstation_backups"
      "/mnt/extpool"
      "/mnt/extpool/vps-backups"
      "/var/lib/llama-server/models" # extpool/llama-models: recordsize 1M, no compression, atime off (AINF-449)
    ];
    nasHostId = "47bff07a";
    # Trees the VPS backup puller reads over plain ssh as akunito, but which a
    # rootless container owns (AkuCraft writes level.dat / playerdata as uid
    # 100999 mode 0600). nas-backup-acl grants akunito read via POSIX ACL, plus a
    # default ACL so the files the servers create later stay readable.
    nasBackupAclPaths = [
      "/mnt/ssdpool/docker/compose/gameservers"
      # State of the on-demand stacks (AINF-401): mariadb/mongo/CWA write as subuids.
      "/mnt/ssdpool/docker/calibre"
      "/mnt/ssdpool/docker/romm"
      "/mnt/ssdpool/docker/unifi"
    ];
    nasAutoSnapshotEnable = true;
    # tailscale = subnet router for 192.168.8/20 → Headscale, cloudflared = tunnel. Until
    # 2026-10-14 both only lived through `restart: unless-stopped`; a `compose down`
    # (migration cut) removed them and nothing brought them back after the reboot.
    # cloudflared is rootless-only (its compose says so): the root copy added 2026-10-14 ran a
    # second connector of the same tunnel with the same token (AINF-458, removed 2026-10-22).
    # tailscale container retired 2026-10-23 (AINF-472): its routes were never approved in
    # Headscale (pfSense is the primary subnet router), it only duplicated the host tailscaled.
    nasRootDockerProjects = [ ];
    nasRootlessDockerProjects = [ "npm" "tinyauth" "cloudflared" "media" "monitoring" ];
    # Stopped by default, started with `nas-svc start <name>` (AINF-401). State lives
    # in /mnt/ssdpool/docker/<name>, NOT under compose/: the VPS "configs" backup job
    # sweeps the whole compose dir except gameservers/.
    # NOT stale, NEVER delete (Diego, AINF-453): stopped/absent containers, their images
    # (kept by nas-svc's nas-ondemand/* tags, not by their containers), volumes, compose dirs and state
    # are the normal idle state. Audits clean caches only: dangling-image/builder/network
    # prune; never `image prune -a`, `volume prune`, `system prune` or rm of these dirs.
    nasOnDemandDockerProjects = [
      "calibre"
      "romm"
      "unifi"
      "gameservers/akucraft-survival"
      "gameservers/akucraft-solo"
      "gameservers/akucraft-creative"
      "gameservers/akucraft-staging"
    ];
    nasOnDemandImageKeepProjects = [ "calibre" "romm" "unifi" ];
    nasUnlistedSweepEnable = true;
    nasSweepExcludeContainers = [ "llama-server" ]; # systemd unit + gate own it; nas-gpu-pre-suspend stops it

    # ============================================================================
    # NFS SERVER — exports for DESK, LAPTOP_X13, VPS, DESK_A, DESK_W11
    # DESK_A (Aga's desktop, WiFi) has no route to the storage VLAN and reaches the
    # NAS over Tailscale (source = its tailnet IP 100.64.0.11), so it's listed by
    # that IP rather than a LAN address.
    # DESK_W11 (NixOS-WSL on the DESK box) is the same case: on Windows the Intel
    # X520 that would carry VLAN 100 gets no traffic from the switch, so there is
    # no storage-VLAN address. It mounts the NAS by its TAILNET address
    # (100.64.0.1), which keeps the client's source as its own tailnet IP
    # 100.64.0.15. Mounting 192.168.20.200 instead would go through the pfSense
    # subnet router, which SNATs to 192.168.20.1 — measured — and authorising that
    # would open the export to every device routing through pfSense.
    # AINF-500 phase 3 (2026-11-03, Opus audit): per-IP only. The /24s were dropped because
    # 192.168.20.0/24 contains 192.168.20.1 (that SNAT), and 192.168.8.x never reaches 2049
    # (port open on bond0 only, rpfilter drops LAN sources there). DESK = 192.168.20.96 (static,
    # VLAN 20); X13 .8, LAPTOP_A .4, DESK_A .11, YOGA .16 over Tailscale. Every client measured
    # in 14 days of mountd logs used a privileged port, so `insecure` stays only on DESK_W11
    # (.15), never seen mounting — drop it once mountd logs it on a port < 1024.
    # ============================================================================
    journalRemoteEnable = true; # AINF-498: receives the VPS journal on :19532 (tailnet; Headscale ACL lets only VPS_PROD@ in)
    # AINF-511: dormant Vaultwarden standby (vault-dr-up / vault-dr-down).
    vaultwardenStandbyEnable = true;
    vaultwardenDomain = "vault.${secrets.publicDomain}"; # must equal VPS_PROD's
    vaultwardenStandbyProbeHost = "vault.${secrets.wildcardLocal}";
    vaultwardenStandbyLanIp = "192.168.8.80"; # enp6s0: pfSense static DHCP map (2026-12-10)
    vaultwardenStandbyProbeIp = "100.64.0.6";
    vaultwardenStandbyPushKeys = [ "from=\"100.64.0.6\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG9REo8hcv2wmDCaA2+9iZ8eW+u9fP8tf/TgfHcGsVAB vaultwarden-dr@vps-prod" ]; # VPS_PROD:/var/lib/vaultwarden-dr-push/id_ed25519.pub
    nfsServerEnable = true;
    nfsExports = ''
      /mnt/ssdpool/media                192.168.20.96(rw,sync,no_subtree_check) 100.64.0.8(rw,sync,no_subtree_check) 100.64.0.15(rw,sync,no_subtree_check,insecure)
      /mnt/ssdpool/workstation_backups  192.168.20.96(rw,sync,all_squash,anonuid=1000,anongid=1000,no_subtree_check) 100.64.0.4(rw,sync,all_squash,anonuid=1000,anongid=1000,no_subtree_check) 100.64.0.8(rw,sync,all_squash,anonuid=1000,anongid=1000,no_subtree_check) 100.64.0.11(rw,sync,all_squash,anonuid=1000,anongid=1000,no_subtree_check) 100.64.0.15(rw,sync,all_squash,anonuid=1000,anongid=1000,no_subtree_check,insecure) 100.64.0.16(rw,sync,all_squash,anonuid=1000,anongid=1000,no_subtree_check)
      /mnt/extpool/downloads            192.168.20.96(rw,sync,all_squash,anonuid=1000,anongid=1000,no_subtree_check) 100.64.0.8(rw,sync,all_squash,anonuid=1000,anongid=1000,no_subtree_check) 100.64.0.15(rw,sync,all_squash,anonuid=1000,anongid=1000,no_subtree_check,insecure)
    '';

    # ============================================================================
    # SERVICES
    # ============================================================================
    # GitHub PAT: lifts the anonymous rate limit on flake-input fetches.
    # homelab/base.nix used to read secrets.githubAccessToken directly into
    # nix.extraOptions (i.e. into the world-readable /etc/nix/nix.conf). It now
    # goes through system/security/nix-access-token.nix, which gates on this
    # flag and writes a 0600 per-user nix.conf instead — so the flag has to be
    # set here or the machine silently falls back to anonymous fetches.
    githubAccessToken = secrets.githubAccessToken;
    # Pull prebuilt paths from DESK's harmonia cache before cache.nixos.org
    # (priority 30 vs 40). Reachable over Tailscale, so it works off-LAN too.
    # Extra substituter only — cache.nixos.org stays, and fallback +
    # connect-timeout mean a sleeping DESK costs seconds, never a failed build.
    # DESK (NixOS) and DESK_W11 (same box booted into Windows) — whichever is up
    # serves; scripts/warm-binary-caches.sh drops the one that does not answer.
    # AINF-505: VPS_PROD build farm first (always on), DESK second; DESK_W11 dropped (off → 5 s timeout per path).
    nixBinaryCacheSubstituters = [ "http://100.64.0.6:5000" "http://100.64.0.5:5000" ];
    nixBinaryCachePublicKeys = [
      "vps-prod-1:dERqEIFT2BO/WX8nubyKmFtInYDt7yjXsVCbnVUkMcs="
      "nixosaku-1:a1t91oU1udPpLWvLr8lWwj2kS5a7lPxhH38p094Ps+s="
      "nixosw11aku-1:AvlQDaw4z34O5P0zgBMmXJKdFN7D4uv/82hCXTWsVqM="
    ];
    tailscaleEnable = true;
    tailscaleLoginServer = "https://${secrets.headscaleDomain}";
    # No subnet routes (AINF-472, 2026-10-23): pfSense is the always-on primary router for
    # 192.168.8/20; this host sleeps 23:00-16:00 and as an approved HA backup it only drew
    # 98 "HA probe: node did not respond" lines/day in Headscale.
    tailscaleAdvertiseRoutes = [ ];
    # Always on the LAN: accept-dns put `~.` -> MagicDNS on tailscale0 and every lookup
    # left via Headscale's global upstream (AINF-450). Tailnet names only, via quad-100.
    tailscaleAcceptDns = false;
    tailscaleDnsDelegates = [
      { domain = "tailnet.${secrets.headscaleDomain}"; dns = [ "100.100.100.100" ]; search = true; }
    ];
    havegedEnable = false;
    # fail2ban off (Opus audit 2026-10-26): nothing public reaches the NAS (no port forwards/UPnP; tunnel hosts behind CF Access),
    # sshd is key-only and every source is in ignoreip, and rootless NPM logs every client as 172.19.0.1 — no jail could ever ban.
    fail2banEnable = false;
    secnewsInventoryEnable = true; # AINF-533: pipeline inventory over a forced-command key
    secnewsInventoryKeys = [
      "from=\"100.64.0.5\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOc/sjJiL9kY+vuM3vjMu4gg7/01GolWEY1EAfvv7ffK secnews@DESK"
      "from=\"100.64.0.8\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBPdwL3RvmqbzosX07udoQbM16xPiTbl8rCFkqA3tIeM secnews@X13"
    ];
    gameSavesHubEnable = true; # AINF-579: ~/GameSaves sync hub, one sandboxed Unison per hub under gameSavesHubDir
    gameSavesHubKeys = {
      akunito = [
        "from=\"100.64.0.5\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICPf3QWskyXP2rX49lNuP35cMWZ5DZ0XhSB7V0Qd1clx gamesaves-akunito@DESK"
        "from=\"100.64.0.11\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDFM7M9djbOJJHmon+jmbLrRGKzETI6M84illxo9ppjG gamesaves-akunito@DESK_A"
      ];
      aga = [
        "from=\"100.64.0.11\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA2MkzFG8RPbE3alvEqHi9MsAeUKKY3Xe7IRmGYz3nvp gamesaves-aga@DESK_A"
      ];
    };
    claudeCodeEnable = true; # Claude Code CLI for remote management

    # Docker — rootless, managed via docker-compose on ssdpool
    # (Compose files at /mnt/ssdpool/docker/compose/)

    # ============================================================================
    # SSH
    # ============================================================================
    sshPort = 22;
    sshHardenEnable = true; # Strict SSH: modern ciphers, auth limits, timeouts
    sshAgentSudoEnable = true; # Passwordless sudo via forwarded SSH agent (matches VPS pattern)
    sshAgentSudoKeys = with import ../lib/agent-sudo-keys.nix; [ desk x13 w11 desk_a ]; # AINF-663
    authorizedKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB4U8/5LIOEY8OtJhIej2dqWvBQeYXIqVQc6/wD/aAon owner@example.com" # Desktop
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAwUXqQXLaKW/WjsZ95fjHKU7sIhNEeqW685TbsrePiK owner@example.com" # Laptop (X13)
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIkhQOHvPAXzA41MYcRBC6Vnv15FDgaFljWVrXoSwk1t akunito@DESK_W11" # DESK_W11 (NixOS-WSL on the DESK box)
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJry3ebbc9eblqUUk/vpoguEtCgapOCO4z98wGuoQSEb akunito@nixosagadesk" # DESK_A akunito (passphrase; AINF-608)
    ];
    # VPS_PROD keys (AINF-511): no shell, see system/app/vps-ssh-gate.nix.
    nasVpsBackupKeys = [ "from=\"100.64.0.6\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIErY0vLODupjDrteqGt3SuNW7neUD/ig7lkMiatcmHOU vps-restic-to-truenas" ]; # restic sftp, nas-restic pulls, prometheus-nas-backup probe, pfSense copies
    # workstation repos: the freshness probe reads them (prometheus-nas-backup.nix); not the parent, it holds the GameSaves hub.
    nasVpsBackupReadPaths = [ "/mnt/ssdpool/docker" ]
      ++ map (h: "/mnt/ssdpool/workstation_backups/${h}/home.restic") [ "nixosaku" "nixosx13aku" "nixosagadesk" "nixosaga" "nixosyogaaga" ];
    nasVpsBackupWritePaths = [ "/mnt/extpool/vps-backups" "/mnt/ssdpool/pfsense-backups" ];
    # akucraft bot (health, idle-stop, start/stop of the NAS game servers) + infra bot (/svc, /restart, /ai).
    # Without it the bot saw every NAS server as "absent" and creative ran for 2 days (2026-08-25).
    nasVpsBotKeys = [ "from=\"100.64.0.6\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICLo+cGyNOJQCaT2YmfJGUbebNetz0eI4RmB5Yfn2eca akunito@vps-prod" ];
    nasVpsBotContainers = [ "minecraft" "mc-mca-staging" "minecraft-solo" "minecraft-creative" ];

    # ============================================================================
    # SWAP
    # ============================================================================
    swapFileEnable = true;
    swapFileSyzeGB = 8;

    # ============================================================================
    # SOFTWARE FLAGS
    # ============================================================================
    systemBasicToolsEnable = true;
    systemNetworkToolsEnable = false;
    sambaEnable = false;
    sunshineEnable = false;
    wireguardEnable = false;
    xboxControllerEnable = false;
    appImageEnable = false;
    starCitizenModules = false;

    # System packages
    systemPackages =
      pkgs: pkgs-unstable: with pkgs; [
        btop
        ethtool # Required for NIC ring buffer tuning (bond-ring-buffers service)
        fzf
        p7zip
        smartmontools
        lm_sensors
        usbutils
        pciutils
        git-crypt
        python3 # Required by autoSystemUpdate.sh autofs/NFS scrub step
        restic # plain restic on PATH (the security.wrappers.restic capability copy is built from pkgs.restic); the VPS repos in extpool/vps-backups are restored/pruned locally (AINF-401)
      ];

    # ============================================================================
    # AUTO-UPGRADE — stable, weekly
    # ============================================================================
    # Off since 2026-10-24 (26.05 channel bump), same reasons as VPS_PROD: the weekly job never fetched origin and
    # its local lock was reverted by the next deploy; a deploy re-enables a stopped timer, hence the flag. Replaced
    # by the AINF-505 build-farm pipeline (NAS autodeploy without -u, Fri ~15:00).
    autoSystemUpdateEnable = false;
    autoUserUpdateEnable = false;
    autoSystemUpdateOnCalendar = "Sat *-*-* 12:05:00"; # During wake hours (11-23)
    # AINF-505 phase 3: the canary before the VPS. The NAS sleeps 23:00–16:00 (rtcwake), so Friday 16:30;
    # Persistent=true runs a missed one at the next wake.
    autoSystemDeployEnable = true;
    autoSystemDeployOnCalendar = "Fri *-*-* 16:30:00";
    autoSystemDeployLockGate = "enforce"; # AINF-637 activated 2026-12-08: first ring (no LockAfter); holds only when the farm index is unreachable, has no record or one for another lock, the gate cannot evaluate, or this node runs a reverted lock
    autoSystemDeployRecheckAfterHours = 4; # AINF-637 phase 4: second pass → confirmed/suspect, only while awake
    autoSystemDeployRecheckWindow = "16:30-22:30";
    rebootNoticeEnable = true; # AINF-637 phase 5: nixos_reboot_state for the VPS reconciler + reboot line in the deploy note
    autoSystemDeployInstallFlags = "-d";
    autoUpgradeRestartDocker = true;
    autoUserUpdateBranch = "release-25.11";

    systemStable = true; # NAS uses stable channel
  };

  userSettings = {
    username = "akunito";
    name = "akunito";
    email = "";
    dotfilesDir = "/home/akunito/.dotfiles";
    extraGroups = [
      "wheel"
      "docker" # For root Docker
      "render" # For Jellyfin GPU access (rootless)
      "video"  # For Jellyfin GPU access (rootless)
    ];

    theme = "io";
    wm = "none";

    gitUser = "akunito";
    gitEmail = "owner@example.com";

    browser = "";
    defaultRoamDir = "Personal.p";
    term = "";
    font = "";

    dockerEnable = true; # Root Docker (nasRootDockerProjects, empty at the moment)
    dockerRootlessEnable = true; # Rootless Docker for media, npm, cloudflared, exporters, monitoring
    virtualizationEnable = false;

    # Minimal user packages
    userBasicPkgsEnable = false;
    userAiPkgsEnable = false;

    homePackages =
      pkgs: pkgs-unstable: with pkgs; [
        # Headless NAS — minimal
      ];

    zshinitContent = ''
      bindkey '\e[1~' beginning-of-line
      bindkey '\e[4~' end-of-line
      bindkey '\e[3~' delete-char

      PROMPT=" ◉ %U%F{cyan}%n%f%u@%U%F{cyan}%m%f%u:%F{yellow}%~%f
      %F{green}→%f "
      RPROMPT="%F{cyan}NAS%f"
      [ $TERM = "dumb" ] && unsetopt zle && PS1='$ '
    '';

    sshExtraConfig = ''
      Host github.com
        HostName github.com
        User akunito
        IdentityFile ~/.ssh/id_ed25519
        AddKeysToAgent yes
    '';
  };
}
