# DESK_A Profile Configuration — Aga's desktop (hostname: nixosagadesk)
#
# Re-parented 2026-07-23: inherits LAPTOP-base.nix (NOT DESK-config.nix).
#   Why: DESK-config is akunito's Sway + homelab/dev rig and imports git-crypt
#   secrets (domains.nix). Aga's machines keep git-crypt
#   LOCKED, and DESK_A diverges from DESK on every major axis (Plasma6 vs Sway,
#   no dev/infra, different AMD hardware). Inheriting LAPTOP-base gives us the
#   shared "personal Plasma6 desktop software" baseline with NO secrets wired in
#   (secrets-free by construction, exactly like LAPTOP_A), then we swap the
#   laptop hardware/power flags for an AMD desktop and add DESK's full gaming
#   stack + a Brother printer.
#
# Hardware: AMD Ryzen 7 7800X3D + Radeon RX 9060 XT (Navi 44, RDNA4), amdgpu.

let
  base = import ./LAPTOP-base.nix;
  # Headscale domain is public — no git-crypt needed on this machine
  headscaleDomain = "headscale.akunito.com";
in
{
  useRustOverlay = false;

  systemSettings = base.systemSettings // {
    # ============================================================================
    # MACHINE IDENTITY
    # ============================================================================
    hostname = "nixosagadesk"; # renamed from "nixosaga" (LAPTOP_A is also nixosaga)
    giteaClientEnable = true; # AINF-505: Gitea host keys in known_hosts (origin = Gitea)
    profile = "personal"; # selects profiles/personal/configuration.nix (LAPTOP-base omits this)
    envProfile = "DESK_A"; # Claude Code context awareness
    # AINF-610: normal Caps for aga and the greeter; Caps = Hyper/Esc while akunito's session is active;
    # both may flip it for their own session with the panel widget (plasmaKeydCapsWidgetEnable).
    keydCapsPerSession = true;
    keydCapsHyperUsers = [ "akunito" ];
    keydCapsToggleUsers = [ "aga" "akunito" ];
    installCommand = "$HOME/.dotfiles/install.sh $HOME/.dotfiles DESK_A -s -u";

    # ============================================================================
    # HARDWARE — AMD CPU + GPU desktop (override LAPTOP-base laptop hardware)
    # ============================================================================
    gpuType = "amd"; # RX 9060 XT — drives amdgpu/ROCm + gaming AMD wrappers (radv)
    amdgpuSuspendWorkaround = true; # RDNA4 SMU suspend regression (as on DESK's RX 9070 XT)
    amdgpuStackPinEnable = true; # AINF-616: kernel + linux-firmware pinned (nixpkgs-amdgpu), Mesa series gated; same as DESK (Diego 2026-12-01)
    kernelModules = [
      "hid_nintendo" # Joy-Con controller
    ];

    # Network (informational fields; wired LAN, reserved by MAC on pfSense)
    ipAddress = "192.168.8.79";
    wifiIpAddress = "192.168.8.79";
    wifiPowerSave = false;   # desktop — override LAPTOP-base (true)
    wifiRegulatoryDomain = "PL"; # its MT7922 boots in "00" = 2.4 GHz only, the 5G AP invisible (2026-11-23)
    extraLoginUsers = [
      { name = "akunito"; description = "akunito"; hmProfile = "DESK_A_AKU"; uid = 1002; umask = "0077";
        # AINF-714: key-only ssh as akunito for automated tests (test-host); Desktop + X13 keys, as authorizedKeys below
        sshKeys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB4U8/5LIOEY8OtJhIej2dqWvBQeYXIqVQc6/wD/aAon owner@example.com" # Desktop
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAwUXqQXLaKW/WjsZ95fjHKU7sIhNEeqW685TbsrePiK owner@example.com" # Laptop (X13)
        ];
      } # his own login + saves; HM = profile DESK_A_AKU (2026-11-23). uid = the one he already has; umask 0077 on his user manager (AINF-609)
      # AINF-628 phase A gate: throw-away account for the fscrypt hand tests (design section 8) before akunito's home is
      # encrypted. Not in wheel; no password in the repo (`sudo passwd fscrypttest` once, runbook). Remove after phase B.
      { name = "fscrypttest"; description = "fscrypt test"; uid = 1628; extraGroups = [ ]; encryptedHome = true; }
    ];
    # AINF-663 (Diego 2026-12-14): Daneel's second real host, a lab account (system/app/daneel-lab.nix): no groups, nothing secret,
    # only X13's public keys (the private halves stay there): the poller's, forced to daneel-agent; a view key, restrict,pty.
    daneelLabEnable = true;
    daneelLabPollerKeys = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMbY40jEyjddmBUncMAWiHyrDH3Sx45WIaIYGN+sOWFU daneel-poller-x13" ];
    daneelLabViewKeys = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINks08M1yXDYyB8OkoC0wy99KBTsMj1UfkxIwzy/VCux daneel-view-x13" ];
    # AINF-663: second remote builder for X13 (has /dev/kvm, the VPS does not): nix-ssh ssh-ng store, system/app/nix-build-serve.nix.
    # Trusted builder for X13; from= pins the key to X13's tailnet IP.
    # X13 opts in per run (/etc/nix/machines-extra), never install.sh: no decrypted dotfiles tree lands on Aga's machine.
    nixBuildServeEnable = true;
    nixBuildServeKeys = [ ''from="100.64.0.8",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICRiqCwsC+p3DnaqplYyO27Iv4ZDKhavJLFozjyuv6+I nix-remote-build@nixosx13aku'' ];
    # Aga's desktop: on top of LAPTOP-base's nixDaemonBackgroundEnable (CPUWeight 10, IO idle, batch), 12 of 16 threads at
    # most even when idle, and fixed memory caps instead of 45/65 % of 30 GB (13.5/19.5 G) so a VM test cannot crowd a game.
    nixDaemonCpuQuota = "1200%";
    nixDaemonMemoryHigh = "14G";
    nixDaemonMemoryMax = "18G";
    nameServers = [ "192.168.8.1" "192.168.8.1" ];
    resolvedEnable = false;

    # ============================================================================
    # POWER — desktop, handed to Plasma 6 / PowerDevil (mirror LAPTOP_A)
    # ============================================================================
    # Override every laptop power/battery flag from LAPTOP-base. No TLP, no
    # battery thresholds, no lid/idle-on-battery logic — Plasma PowerDevil owns
    # energy management (Settings → Power Management).
    enableLaptopPerformance = false;   # override LAPTOP-base (true)
    TLP_ENABLE = false;                # override LAPTOP-base (true) — laptop-only
    power-profiles-daemon_ENABLE = true;  # drives Plasma power profiles
    powerManagement_ENABLE = true;     # REQUIRED for PowerDevil/upower Energy page
    powerKey = "ignore";               # override LAPTOP-base "suspend" (desktop)
    greeterLidSuspendEnable = false;    # override LAPTOP-base (desktop, no lid)
    swaySmartLidEnable = false;         # no lid
    swayIdlePowerAwareEnable = false;   # Sway/laptop only
    swayBatteryReduceEffects = false;   # no battery
    hibernateEnable = false;            # no hibernate on this desktop
    swapRandomEncryptionDevice = "/dev/disk/by-partuuid/d2c03b52-c559-427a-879b-b3737f216d99"; # AINF-609: nvme0n1p3 (41G) with a fresh key per boot; PARTUUID read with lsblk 2026-12-01
    # AINF-571 (2026-11-22): systemd stage 1 (scripted initrd is removed in 26.11). Two LUKS devices typed at the console
    # (root + /home); home waits for root so it takes the cached passphrase: one prompt if both share it (a different
    # /home passphrase = a second prompt, like reusePassphrases before).
    initrdSystemdEnable = true;
    initrdLuksPrimary = "luks-978d9fd9-07b8-4826-8b9f-0f737f6c9194"; # root (nvme0n1p2); /home = luks-5901b972…
    laptopPowerTuningEnable = false;    # laptop idle power tuning
    bluetoothPowerOnBoot = true;        # desktop — radio on at boot (override LAPTOP-base false)
    autoSuspendInhibit = true;          # NEVER idle-suspend: PowerDevil was auto-suspending this
                                        # always-on desktop, dropping SSH + risking missed backups.
                                        # Energy GUI stays usable; only the suspend is blocked.

    # ============================================================================
    # DESKTOP ENVIRONMENT — Plasma 6 ONLY, no Sway/wlroots tooling
    # ============================================================================
    # LAPTOP-base ships a Sway environment (stylix/swww/waypaper/nwg/kanshi/
    # swaysome). DESK_A is Plasma 6 (userSettings.wm inherited "plasma6"), so
    # disable ALL of it — the user explicitly wants no Sway stuff (incl. stylix).
    enableSwayForDESK = false;
    stylixEnable = false;             # Plasma has its own theming
    swwwEnable = false;               # Sway wallpaper daemon
    waypaperEnable = false;           # Sway wallpaper GUI (broke HM under DESK)
    nwgDisplaysEnable = false;        # wlroots monitor GUI
    kanshiImperativeMode = false;     # wlroots monitor manager
    swaysomeNativeGroups = false;     # Sway workspace groups

    # ============================================================================
    # SECURITY / SUDO
    # ============================================================================
    fuseAllowOther = false;
    pkiCertificates = [ ];
    sudoAskpassEnable = true;              # GUI askpass when sudo has no TTY
    sudoTimestampTimeoutMinutes = 15;      # AINF-609/613: was 180 + global: one sudo gave root to every aga process for 3 h
    sudoTimestampType = "tty";              # per terminal (ppid without one); sudo over `ssh -A` authenticates with the agent each time
    coredumpStorageNone = true;            # AINF-609: no cores of either user's processes on disk (833 of akunito's were)
    resticWrapper = false;                 # AINF-609: no read-anything restic binary owned by aga; home_backup gets plain restic (restic.nix)
    sshAgentSudoEnable = true;             # passwordless sudo over `ssh -A` (authorized key)
    sshAgentSudoKeys = with import ../lib/agent-sudo-keys.nix; [ desk x13 ]; # AINF-663: as authorizedKeys below
    fscryptEnable = true;                  # AINF-628 phase A: pam_fscrypt + home-lock machinery; akunito's home is not encrypted yet
    gpgPinentryUseWallet = true;           # pinentry may save/read the ssh key passphrase in KWallet, like Sway hosts (AINF-619, Diego 2026-11-30)
    authorizedKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB4U8/5LIOEY8OtJhIej2dqWvBQeYXIqVQc6/wD/aAon owner@example.com" # Desktop
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAwUXqQXLaKW/WjsZ95fjHKU7sIhNEeqW685TbsrePiK owner@example.com" # Laptop (X13)
    ];
    # AINF-628 hand test 8.14 on the test account: Diego's DESK/X13 keys + its password. akunito joins in phase B with
    # his rotated key.
    sshPasswordUnlockUsers = [ { name = "fscrypttest"; keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB4U8/5LIOEY8OtJhIej2dqWvBQeYXIqVQc6/wD/aAon owner@example.com"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAwUXqQXLaKW/WjsZ95fjHKU7sIhNEeqW685TbsrePiK owner@example.com"
    ]; } ];

    # ============================================================================
    # PRINTING — Brother laser (brlaser driver)
    # ============================================================================
    servicePrinting = true;   # CUPS + brlaser + USB auto-enable
    networkPrinters = true;    # avahi/mDNS discovery
    serviceScannerEnable = false; # no scanner for now

    # ============================================================================
    # GAMING (system side) — full stack like DESK
    # ============================================================================
    gamemodeEnable = true;        # GameMode perf tuning (+ AMD split_lock_detect=off)
    sharedGamesEnable = true;     # AINF-623: /home/games (+ /Games link), group gamers, perms timer — every game once, for both users
    sharedGamesUsers = [ "aga" "akunito" ];
    sharedSteamLibraryEnable = true; # AINF-624: /home/games/SteamLibrary in both users' Steam; prefixes + shader cache stay per user
    xboxControllerEnable = true;  # xpadneo
    joycondEnable = true;         # Joy-Con daemon
    prismLauncherEnable = true;   # Prism Launcher (Minecraft over Tailscale/AkuCraft)
    akucraftInstances = [ "creative" ]; # only the shared build world; prod/staging/solo are not hers
    sunshineEnable = false;       # streaming off (stable pkg unreliable, as on LAPTOP_A)

    # ============================================================================
    # TAILSCALE / HEADSCALE (self-hosted) — desktop always on LAN
    # ============================================================================
    # Pull prebuilt paths from DESK's harmonia cache before cache.nixos.org
    # (priority 30 vs 40) over Tailscale. Extra substituter only — cache.nixos.org
    # stays, and fallback + connect-timeout mean a sleeping DESK costs seconds.
    # DESK (NixOS) and DESK_W11 (same box booted into Windows) — whichever is up
    # serves; scripts/warm-binary-caches.sh drops the one that does not answer.
    # AINF-528 (2026-11-04): VPS_PROD build farm first (always on, builds this profile), DESK second;
    # without it LAPTOP_YOGA's 26.05 bump took 0 paths from the farm and built 524 locally.
    nixBinaryCacheSubstituters = [ "http://100.64.0.6:5000" "http://100.64.0.5:5000" "http://100.64.0.15:5000" ];
    # nix-daemon trusts only root (aga + akunito were trusted through @wheel). First of the workstations; the others follow
    # after scripts/tests/nix-untrusted-user-test.sh passes here (2026-12-02).
    nixTrustAdminUsers = false;
    nixBinaryCachePublicKeys = [
      "vps-prod-1:dERqEIFT2BO/WX8nubyKmFtInYDt7yjXsVCbnVUkMcs="
      "nixosaku-1:a1t91oU1udPpLWvLr8lWwj2kS5a7lPxhH38p094Ps+s="
      "nixosw11aku-1:AvlQDaw4z34O5P0zgBMmXJKdFN7D4uv/82hCXTWsVqM="
    ];
    tailscaleEnable = true;
    tailscaleLoginServer = "https://${headscaleDomain}";
    tailscaleAcceptRoutes = false; # already on LAN — reach peers by tailscale IP
    tailscaleAcceptDns = false;    # keep pfSense DNS
    tailscaleLanAutoToggle = false;
    tailscaleGuiAutostart = true;  # autostart Trayscale in Plasma 6
    tailscaleOperator = "aga";     # let aga control tailscaled (Trayscale/CLI) without sudo

    # ============================================================================
    # MONITORING
    # ============================================================================
    prometheusWorkstationExporterEnable = true; # update/disk/backup metrics
    infraNotifyEnable = true; infraNodeName = "desk_a"; infraBotUrl = "http://100.64.0.6:8765"; # deploy announcements to Infra Alerts (AINF-368)
    allowedTCPPorts = [ 9100 ];                  # prometheus workstation exporter

    # ============================================================================
    # WORKSTATION BACKUP → NAS (over Tailscale)
    # ============================================================================
    # DESK_A is on WiFi with NO route to the storage VLAN (pfSense firewalls it),
    # so it reaches the NAS over Tailscale (100.64.0.1) instead of 192.168.20.200.
    # The NAS export allows DESK_A's tailnet IP 100.64.0.11 (see NAS_PROD-config).
    # restic backup of /home/aga (excludes Games/ + Bottles) → NAS
    # /mnt/ssdpool/workstation_backups/nixosagadesk/home.restic, keyed by the local
    # file ~/myScripts/restic.key (NOT git-crypt — DESK_A stays secrets-free).
    homeBackupEnable = true;
    homeBackupOnCalendar = "0/6:00:00"; # every 6h; only the 18:00 run lands (NAS sleeps 23:00–16:00)
    homeBackupCallNextEnabled = false;
    homeBackupUser = "aga";             # override default akunito
    homeBackupExecStart = "/run/current-system/sw/bin/sh /home/aga/.dotfiles/scripts/backup-manager.sh --auto --target nfs --job home";
    homeBackupExtraUsers = [ { user = "akunito"; repo = "home-akunito.restic"; } ]; # AINF-617: his own job/key/repo; key /home/akunito/myScripts/restic.key (akunito 0600) must exist before the first run, else every hourly run fails (the deploy itself does not care)
    nfsBackupEnable = true;

    # NFS client — on-demand autofs over Tailscale. On-demand so it mounts when
    # it is used (Tailscale up by then), not at early boot; soft + retry=0
    # (nfs_client.nix) means a sleeping NAS fails fast, never hangs. A share that
    # goes stale after mounting is reaped by nfs-unmount-unreachable, which is
    # automatic for every NFS client.
    nfsClientEnable = true;
    nfsMounts = [
      {
        what = "100.64.0.1:/mnt/ssdpool/workstation_backups";
        where = "/mnt/NFS_Backups";
        type = "nfs";
        options = "noatime,rsize=1048576,wsize=1048576,nfsvers=4.2,tcp,soft,retrans=3,timeo=50";
      }
      # DESK's two Games drives, READ-ONLY, mirroring LAPTOP_A. `ro` here is only
      # a local promise — root on this machine could remount rw — so the real
      # guarantee is the matching ro entry for 100.64.0.11 in DESK's nfsExports.
      #
      # Addressed by DESK's Tailscale IP even though this machine is on the same
      # LAN and runs with accept-routes off: it keeps one address for DESK across
      # both Aga machines, and Tailscale still builds a direct LAN path, so the
      # WiFi link is the bottleneck rather than the tunnel.
      {
        what = "100.64.0.5:/mnt/DATA/Games";
        where = "/mnt/DESK_Games_DATA";
        type = "nfs";
        options = "noatime,ro,rsize=1048576,wsize=1048576,nfsvers=4.2,tcp,soft,retrans=3,timeo=50";
      }
      {
        what = "100.64.0.5:/mnt/DATA_SATA3/Games";
        where = "/mnt/DESK_Games_SATA3";
        type = "nfs";
        options = "noatime,ro,rsize=1048576,wsize=1048576,nfsvers=4.2,tcp,soft,retrans=3,timeo=50";
      }
      # The same two drives when the DESK box is booted into Windows (DESK_W11,
      # unfs3 inside WSL — see system/app/nfs-userspace.nix). Separate mount
      # points: NFSv3 on another node, so it cannot share the DESK units. Read-only.
      {
        what = "100.64.0.15:/mnt/d/Games";
        where = "/mnt/DESK_W11_Games_DATA";
        type = "nfs";
        options = "ro,noatime,rsize=1048576,wsize=1048576,vers=3,tcp,port=2049,mountport=2049,nolock,soft,retrans=3,timeo=50";
      }
      {
        what = "100.64.0.15:/mnt/e/Games";
        where = "/mnt/DESK_W11_Games_SATA3";
        type = "nfs";
        options = "ro,noatime,rsize=1048576,wsize=1048576,vers=3,tcp,port=2049,mountport=2049,nolock,soft,retrans=3,timeo=50";
      }
    ];
    nfsAutoMounts = [
      {
        where = "/mnt/NFS_Backups";
        automountConfig = { TimeoutIdleSec = "600"; };
      }
      {
        where = "/mnt/DESK_Games_DATA";
        automountConfig = { TimeoutIdleSec = "600"; };
      }
      {
        where = "/mnt/DESK_W11_Games_DATA";
        automountConfig = { TimeoutIdleSec = "600"; };
      }
      {
        where = "/mnt/DESK_W11_Games_SATA3";
        automountConfig = { TimeoutIdleSec = "600"; };
      }
      {
        where = "/mnt/DESK_Games_SATA3";
        automountConfig = { TimeoutIdleSec = "600"; };
      }
    ];

    # ============================================================================
    # DEV / AI — off (not a dev machine)
    # ============================================================================
    developmentToolsEnable = false;
    aichatEnable = false;
    nixvimEnabled = false;
    lmstudioEnabled = false;
    voxtypeEnable = false; # Sway-keybind dictation — not on Plasma
    starCitizenModules = false;

    # ============================================================================
    # CHANNEL — stable (nixos-26.11 since 2026-12-14, 26.05 from 2026-10-24; user wants stable on DESK_A)
    # ============================================================================
    systemStable = true; # override LAPTOP-base (false)

    # ============================================================================
    # AUTO-UPDATE — autoSystemDeploy (AINF-505): origin/main once the farm built DESK_A, Saturday 16:00 (AINF-637 ring 3), then the
    # LAPTOP-base retry mode (often off: boot+20 min, resume, every 3 h). Replaced autoSystemUpdate/autoUserUpdate
    # (local lock bump + HM CLI pinned to release-25.11) on 2026-10-24.
    # ============================================================================
    autoSystemDeployEnable = true;
    autoSystemDeployUser = "aga";
    autoSystemDeployOnCalendar = "Sat *-*-* 16:00:00"; # AINF-637 ring 3
    autoSystemDeployLockGate = "enforce"; # AINF-637 activated 2026-12-08
    autoSystemDeployLockAfter = [ "VPS_PROD" ];
    autoSystemDeployLockMinAgeHours = 26;
    autoSystemUpdateEnable = false;
    autoUserUpdateEnable = false;

    # System packages
    systemPackages = pkgs: pkgs-unstable: [
      pkgs.tldr
    ];

  };

  userSettings = base.userSettings // {
    # ============================================================================
    # USER IDENTITY
    # ============================================================================
    username = "aga";
    name = "aga";
    # LAPTOP-base minus "input" (AINF-609 F6): /dev/input/event* are root:input 0660, so a member reads every keystroke on
    # the seat, the other user's password included. keyd/joycond run as root; gamepads (event*) and /dev/uinput get a uaccess
    # ACL for the active session. Also the groups of akunito (extraLoginUsers copies this list).
    extraGroups = [ "networkmanager" "wheel" "dialout" ];
    plasmaKeydCapsWidgetEnable = true; # AINF-610: Caps Hyper/normal toggle widget (aga; DESK_A_AKU inherits it)
    email = "owner@example.com";
    dotfilesDir = "/home/aga/.dotfiles";
    # wm ("plasma6"), theme ("ashes"), browser (vivaldi), term (kitty),
    # fileManager (dolphin), font, git*, zshinitContent, sshExtraConfig — all
    # inherited from LAPTOP-base.

    dockerEnable = false;
    virtualizationEnable = true;
    libvirtPolkitAuth = true;   # aga out of libvirtd: qemu:///system RW asks for an admin password (polkit), not silent root
    qemuGuestAddition = false;

    # ============================================================================
    # PACKAGES
    # ============================================================================
    userBasicPkgsEnable = true;
    userThunderbirdEnable = false; # Aga does not use Thunderbird (same as LAPTOP_A)
    userAiPkgsEnable = false; # no big AI (lmstudio/ollama)
    homePackages = pkgs: pkgs-unstable: [
      pkgs.clinfo                     # OpenCL diagnostics
      pkgs.kdePackages.dolphin        # file manager
      pkgs-unstable.kdePackages.kcalc # calculator
    ];

    # ============================================================================
    # GAMING (user side) — Steam + Proton + Lutris + Bottles + light games
    # ============================================================================
    gamesEnable = true;         # master gate
    gamesLightEnable = true;    # RetroArch, emulators, pegasus, light games
    protongamesEnable = true;   # Wine, Bottles, Lutris, Proton (AMD-wrapped)
    gamingStackPinEnable = true; # AINF-615: same pinned GE-Proton + umu runtime as DESK (aga and akunito)
    steamPackEnable = true;     # Steam (+ gamescope, mangohud)
    starcitizenEnable = false;
    GOGlauncherEnable = false;
    dolphinEmulatorPrimehackEnable = false;
    rpcs3Enable = false;
    # AINF-579: ~/GameSaves <-> NAS hub (Unison, every 10 min + when user@ stops = logout, no linger here).
    # Hub "aga" = her own folder on the NAS (her key opens only that hub); DESK_A_AKU overrides to "akunito".
    # Until the key printed by the activation (~/.ssh/gamesaves_ed25519.pub) is in NAS_PROD gameSavesHubKeys every
    # run fails at the ssh login (only its state dirs get created); without ~/GameSaves it exits 0 before that.
    gameSavesSyncEnable = true;
    gameSavesSyncHub = "aga";
  };
}
