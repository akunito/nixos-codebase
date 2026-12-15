# Default systemSettings and userSettings
# These are the common values shared across all profiles
# Profile-specific configs will override these values

{ pkgs, ... }:

let
  # AINF-644 P2: flags of the private features (lib/defaults-private.nix: class private, never published; plaintext
  # because Aga's machines evaluate a locked checkout). Its keys are disjoint from these, except the overrides it names.
  priv = import ./import-private.nix ./defaults-private.nix { systemSettings = { }; userSettings = { }; };
in
{
  systemSettings = {
    # System architecture - most profiles use x86_64-linux
    system = "x86_64-linux";

    # Common defaults (profile-specific values will override)
    timezone = "Europe/Warsaw";
    locale = "en_US.UTF-8";
    timeLocale = "en_GB.UTF-8"; # Locale for time/date formatting (uses Monday as first day of week)
    bootMode = "uefi";
    bootMountPath = "/boot";
    bootEspPrivate = false; # true: force fmask/dmask=0077 on the vfat bootMountPath. nixos-generate-config copies the LIVE mount options, so a host installed with 0022 keeps it forever (VPS: bootctl "random-seed … world accessible"); needs a reboot
    grubDevice = "";
    grubEnableCryptodisk = false; # Enable GRUB cryptodisk support for encrypted /boot (LUKS)

    # GPU defaults
    gpuType = "intel"; # Options: "amd", "intel", "nvidia", "none" (for VMs/containers)
    nouveauBlacklistEnable = false; # dGPU present but no driver wanted yet (homelab profile)
    rgbOffOpenrgbArgs = []; # fixed devices; this or rgbOffUsbDevices non-empty = system/hardware/rgb-off.nix runs `openrgb --noautoconnect <args>` at boot + after resume
    rgbOffUsbDevices = []; # [ { id = "vvvv:pppp"; args = [ … ]; } ] removable devices: hotplug re-runs rgb-off, args appended only while the id is on the USB bus ([] args = re-run only)
    # NVIDIA (system/hardware/nvidia.nix, only read when gpuType = "nvidia"; headless compute)
    nvidiaDriverChannel = "production";     # attr of boot.kernelPackages.nvidiaPackages; 25.11: stable == production == 580.142
    nvidiaOpenKernelModule = true;          # Turing+ (RTX 20xx and newer); false only for Pascal and older
    nvidiaPersistencedEnable = false;       # headless: keep the GPU initialised with no client attached
    nvidiaPowerManagementEnable = false;    # NVreg_PreserveVideoMemoryAllocations + nvidia-suspend/resume (boxes that S3)
    nvidiaContainerToolkitEnable = false;   # CDI for docker (root + rootless): --device nvidia.com/gpu=all
    nvidiaPowerLimitWatts = null;           # int = `nvidia-smi -pl` at boot and after every resume; null = leave the VBIOS default
    nvidiaGpuExporterEnable = false;        # prometheus nvidia_gpu_exporter (nvidia-smi based)
    nvidiaGpuExporterPort = 9835;
    # Version pins (system/hardware/kernel-pins.nix, homelab only; AINF-405). null = no pin, no assertion.
    kernelSeries = null;        # "6_12" -> boot.kernelPackages = pkgs.linuxPackages_6_12 from the profile's own nixpkgs
    nvidiaDriverSeries = null;  # "580" -> build fails when hardware.nvidia.package leaves 580.x
    zfsSeries = null;           # "2.4" -> build fails when boot.zfs.package leaves 2.4.x or its kmod differs from userland

    # Kernel defaults
    kernelPackages = pkgs.linuxPackages_latest;
    kernelModules = [
      # i2c modules removed - not needed in VMs/containers
      # Physical machines can add back if needed for lm-sensors, OpenRGB, or ddcutil
    ];

    # Security defaults
    fuseAllowOther = false;
    doasEnable = false;
    sudoEnable = true;
    DOASnoPass = false;
    wrappSudoToDoas = false;
    sudoNOPASSWD = true;
    wheelNeedsPassword = true; # Set to false for fully passwordless sudo (including sudo -v)
    # Sudo timestamp timeout (minutes). When set, applies as:
    #   Defaults:<user> timestamp_timeout=<minutes>
    # Keep null to use system default.
    sudoTimestampTimeoutMinutes = null;
    # timestamp_type written with the timeout above: "global" = one ticket for every process of the user (one sudo primes
    # all panes); "tty" = per terminal, ppid without one (AINF-609 DESK_A: a sudo in one place no longer gives root to every other process of the user)
    sudoTimestampType = "global";
    # SSH agent authentication for sudo (allows passwordless sudo over SSH with agent forwarding)
    # When enabled, sudo authenticates via forwarded SSH agent (-A flag)
    # Local sessions without agent still require password
    sshAgentSudoEnable = false;
    # GUI askpass: show password dialog for non-TTY sudo (e.g., Claude Code)
    # Installs lxqt-openssh-askpass and sets SUDO_ASKPASS environment variable
    sudoAskpassEnable = false; # Default off (LXC/WSL have no display); profiles enable explicitly
    sudoAskpassWindowsNative = false; # NixOS-WSL only: the askpass is a native Windows dialog started through interop (zenity stays as the fallback). WSLg on DESK_W11 paints one window per boot and no other (2026-10-02)
    sshAgentSudoAuthorizedKeysFiles = [ "/etc/ssh/authorized_keys.d/%u" ];
    # K (AINF-663): sudo takes the keys of /etc/ssh/sudo_authorized_keys.d/<user> alone, whatever the line above says, so that a key that may log in (a service's, with command=) is not a sudo key. Switched on one host at a time (tests/sudo-keys.nix).
    sshAgentSudoOwnKeys = false;
    sshAgentSudoKeys = null; # the keys of that file, from lib/agent-sudo-keys.nix; with the flag it has to be set: never whatever may log in
    sudoCommands = [
      {
        command = "/run/current-system/sw/bin/systemctl suspend";
        options = [ "NOPASSWD" ];
      }
      {
        command = "/run/current-system/sw/bin/systemctl suspend-then-hibernate";
        options = [ "NOPASSWD" ];
      }
      {
        command = "/run/current-system/sw/bin/systemctl hibernate";
        options = [ "NOPASSWD" ];
      }
      # NOTE: `restic` deliberately has NO passwordless entry.
      # `sudo restic` with NOPASSWD+SETENV is an unauthenticated root shell:
      # restic's rclone backend takes an arbitrary program
      # (`-o rclone.program=<cmd>`) and executes it, so any local process
      # running as this user could become root without a prompt.
      #
      # Nothing needs it: backups go through the security.wrappers.restic
      # binary (cap_dac_read_search, no sudo) — see system/security/restic.nix
      # and scripts/backup-manager.sh, which calls /run/wrappers/bin/restic.
      # Interactive `sudo restic` still works, it just asks for a password
      # (via the zenity askpass dialog when there's no TTY).
    ];
    pkiCertificates = [ ];
    # AINF-717 (interim until AINF-716): NOPASSWD for the deploy helper (dotfiles-deploy-root: install.sh's root steps,
    # fixed checkout + envProfile, root-equivalent by design), read-only listings and systemctl on agentSudoUnits
    # (system/security/agent-sudo.nix)
    agentSudoEnable = false;
    agentSudoUnits = [ ]; # full unit names, e.g. "ollama.service": start/stop/restart/reset-failed without a password
    win11VmctlEnable = false; # AINF-717: root wrapper for the win11 guest only (keys, tablet, screenshot, power), NOPASSWD (system/app/win11-vmctl.nix)

    # Polkit defaults
    polkitEnable = false;
    polkitRules = ''
      polkit.addRule(function(action, subject) {
        if (
          subject.isInGroup("users") && (
            // Allow running rsync and restic
            (action.id == "org.freedesktop.policykit.exec" &&
              (action.lookup("command") == "/run/current-system/sw/bin/rsync" ||
              action.lookup("command") == "/run/current-system/sw/bin/restic"))
          )
        ) {
          return polkit.Result.YES;
        }
      });
    '';

    # Backup defaults
    resticWrapper = true; # false: no cap_dac_read_search binary (owner-only, read-any-file); home_backup then gets BACKUP_RESTIC_BIN = plain restic (restic.nix)
    rsyncWrapper = true;
    homeBackupEnable = false;
    homeBackupDescription = "Backup Home Directory with Restic";
    homeBackupExecStart = "/run/current-system/sw/bin/sh /home/akunito/.dotfiles/scripts/backup-manager.sh --auto --target nfs --job home";
    homeBackupUser = "akunito";
    homeBackupTimerDescription = "Timer for home_backup service";
    homeBackupOnCalendar = "0/6:00:00";
    # Laptops: run when the machine is actually up (boot + resume + retry) and skip while the last
    # success is fresh. null = plain OnCalendar + Persistent (servers/desktops).
    homeBackupRetryEvery = null;        # systemd span, e.g. "1h": timer also fires OnBootSec=15min, OnUnitInactiveSec=<span>, and at resume
    homeBackupMinIntervalHours = null;  # e.g. 20: a run is skipped while the last SUCCESS stamp is younger than this
    homeBackupExtraUsers = [ ];         # AINF-617: [ { user = "x"; repo = "home-x.restic"; } ] → unit home_backup_x, as x, own ~/myScripts/restic.key + repo (restic.nix)
    homeBackupCallNextEnabled = false;
    homeBackupCallNext = [ "remote_backup.service" ];
    # AINF-631: every home_backup* job stamps /var/lib/<stateDir>/<unit>.last-success on exit 0 (also without laptop mode)
    # and backup-age-metrics exports it through the node exporter textfile collector (needs a node exporter on the host).
    homeBackupAgeMetricEnable = false;
    # AINF-629: home_backup* use --target rest (restic rest-server on the NAS, append-only, private repos) instead of NFS.
    # Login per job: homeBackupRestLogin (main job), restLogin in each homeBackupExtraUsers entry. Per user, 0600: login password
    # ~/myScripts/restic-rest.pass, NEW repo key ~/myScripts/restic-rest.key (never the NFS-era restic.key). Retention then runs
    # on the NAS (resticRestServerPruneRepos), not on the client.
    homeBackupRestEnable = false;
    homeBackupRestUrl = "http://100.64.0.1:8010";
    homeBackupRestLogin = null;

    # AINF-629 server side (NAS): system/app/restic-rest-server.nix
    resticRestServerEnable = false;
    resticRestServerListen = "100.64.0.1:8010";                  # tailnet address only (asserted)
    resticRestServerDataDir = "/mnt/ssdpool/restic-server";      # its own ZFS dataset, NOT inside the NFS-exported workstation_backups
    resticRestServerHtpasswdFile = "/var/lib/restic-rest-server/htpasswd"; # root 0600, bcrypt, made by hand on the NAS
    resticRestServerExtraFlags = [ ];
    resticRestServerPruneKeyDir = "/var/lib/restic-prune";       # root 0700; <login>--<repo>.key, root 0400
    resticRestServerPruneRepos = [ ];                            # [ { login = "deska-aga"; repo = "home.restic"; } ]
    resticRestServerPruneOnCalendar = "Sun *-*-* 16:30:00";
    resticRestServerPruneRetention = "--keep-daily 7 --keep-weekly 4 --keep-monthly 3"; # = RETENTION_HOME in backup-manager.sh

    remoteBackupEnable = false;
    remoteBackupDescription = "Copy Restic Backup to Remote Server";
    remoteBackupExecStart = "/run/current-system/sw/bin/sh /home/akunito/myScripts/personal_backup_remote.sh";
    remoteBackupUser = "akunito";
    remoteBackupTimerDescription = "Timer for remote_backup service";

    nfsBackupEnable = false; # Documentation flag - actual NFS mount configured via nfsMounts

    # OpenClaw sanitizer timers (CSV + memory file sanitizers)
    openclawSanitizersEnable = false;

    # OpenClaw Matrix bridge (E2E encrypted Matrix channels for agents + Telegram fallback)
    openclawMatrixBridgeEnable = false;

    # VPS Restic backup to TrueNAS (via SFTP over Tailscale)
    vpsResticBackupEnable = false;
    vpsResticTarget = "nas-aku";           # NAS Tailscale hostname (resolves via MagicDNS)
    vpsResticTargetUser = "akunito";  # NixOS NAS uses akunito (no truenas_admin user)
    vpsResticNextcloudSchedule = "Sun *-*-* 20:00:00"; # OnCalendar of vps-restic-nextcloud
    vpsResticImmichSchedule = "Sun *-*-* 21:00:00";    # OnCalendar of vps-restic-immich

    # Extra login accounts besides userSettings.username: [ { name = "akunito"; description = "akunito"; } ]. They get
    # userSettings.extraGroups (+ gamemode), NOT the groups other modules add to the primary user (libvirtd, lp/scanner,
    # docker...). No password here (`sudo passwd NAME` once). Their Home Manager = a derived profile with that
    # username and homeManagerOnly = true (DESK_A_AKU), activated as that user; `hmProfile = "DESK_A_AKU";` on the entry
    # makes autoSystemDeploy (not a manual install.sh) rebuild + activate it after the owner's home-manager switch.
    # Optional per entry: `uid = 1002;` (pins the uid it already has) and `umask = "0077";` (needs uid: drop-in UMask=
    # on user@<uid>.service, so the systemd --user manager and the whole graphical session inherit it; AINF-609).
    # `encryptedHome = true;` (needs uid + fscryptEnable): the home is an fscrypt v2 directory unlocked by the login
    # password; home-lock-<name> locks it after user@<uid> stops (system/security/fscrypt-home.nix, AINF-628).
    # `extraGroups = [ ];` overrides userSettings.extraGroups (a test account outside wheel).
    # `sshKeys = [ "ssh-ed25519 …" ];`: key-only ssh login (AllowUsers + keys in /etc/ssh/authorized_keys.d; the user's
    # ~/.ssh/authorized_keys is still read too; not with encryptedHome nor for userSettings.username, AINF-714).
    extraLoginUsers = [ ];
    # AINF-628: pam_fscrypt (unlock at login, unlock_only), pam_unix `required` in the password stack of passwd/login,
    # the home-lock login wait; fscrypt CLI. Unlocks nothing for users without a login protector, but runs for everyone:
    # a wrong password is asked twice per attempt, /run/fscrypt/<uid>.count per user (system/security/fscrypt-home.nix).
    fscryptEnable = false;
    # [ { name = "x"; keys = [ "ssh-ed25519 ..." ]; } ]: ssh as x needs a key (from /etc/ssh/authorized_keys.d) AND x's
    # password (which unlocks an encrypted home); sshd's PAM auth gets pam_unix. Needs fscryptEnable. Everyone else: key only.
    sshPasswordUnlockUsers = [ ];
    # AINF-663: a lab account for Daneel's two-machine runs (system/app/daneel-lab.nix): its own group, linger, tmux + daneel-agent, no
    # network but replies, no /mnt, no nix daemon. Keys are bare public keys ("type base64 comment"): the module adds the options.
    daneelLabEnable = false;
    daneelLabUser = "daneellab";
    daneelLabUid = 1663;
    daneelLabPollerKeys = [ ]; # restrict,command="<agent> forced"
    daneelLabViewKeys = [ ]; # restrict,pty
    # A profile that only exists for its homeConfiguration (another user on a machine whose system is another
    # profile): its nixosConfiguration fails to evaluate, so it can never be deployed by mistake.
    homeManagerOnly = false;

    # Network defaults
    networkManager = true;
    useNetworkd = false; # Use systemd-networkd instead of NetworkManager (for headless servers)
    defaultGateway = null;
    nameServers = [
      "192.168.8.1"
      "192.168.8.1"
    ];
    dnsSearchDomains = [ ]; # resolv.conf "search" line (short MagicDNS names)
    wifiPowerSave = true;
    wifiRegulatoryDomain = ""; # ISO country ("PL") set on every wifi card at plug/boot; "" = leave it to the card (some MT7922 start in "00" = no 5 GHz)
    resolvedEnable = false;

    # VPS static networking (only used by VPS profiles, defaults are no-ops)
    vpsStaticIp = "";
    vpsStaticCidr = "";
    vpsGateway = "";
    vpsSubnetMask = "";
    vpsInterface = "ens3";

    # Prism Launcher + AkuCraft client instances (user/app/games/minecraft-client-mods.nix).
    prismLauncherEnable = false; # Install Prism Launcher and seed the AkuCraft instances (per-profile)
    # Which AkuCraft instances Prism Launcher gets seeded with, by key:
    #   "prod" :25565 · "staging" :25599 · "solo" :25567 · "creative" :25566
    # Default is the PUBLIC pair. Solo and Creative are private worlds, so a
    # machine has to opt into them - seeding Aga's desktop an instance aimed at
    # a private single-player world is noise. Only read when
    # prismLauncherEnable is true.
    akucraftInstances = [ "prod" "staging" ];
    # Route every Prism Launcher instance through `gamemoderun`, which makes
    # GameMode's custom.start/end hooks fire — and those hold the local-LLM
    # gaming lock, so the GPU is never shared between Minecraft and inference.
    # Needs gamemodeEnable and one of llamaServerEnable/ollamaServerEnable to be
    # worth anything. See user/app/games/minecraft-client-mods.nix.
    prismLauncherGamemodeWrapper = false;

    # Webcam controls persistence (v4l2 brightness/contrast/etc. across reboot + hotplug)
    webcamControlsEnable = false; # Enable udev+systemd reapply of v4l2 controls
    rpiDebugProbeEnable = false; # udev access to the Raspberry Pi Debug Probe USB node (SWD flashing of Pico boards)
    inputHardeningEnable = false; # AINF-708: keyboard hidraw nodes lose their per-session ACL, sway-apps test devices get one; pair it with dropping "input" from the user's extraGroups (system/hardware/input-hardening.nix)
    btAudioAutoDefaultEnable = false; # bt-audio-default user unit: a Bluetooth headset that connects becomes the default sink + source (its WirePlumber headset loopback); on disconnect the previous defaults come back
    btAudioFallbackSink = ""; # with the above: default sink to put back when the one before the headset is unknown (after a login); "" = leave it to WirePlumber
    btAudioFallbackSource = ""; # same for the source (the raw microphone, not its noise-suppressed node)
    keydCapsPerSession = false; # keyd (Sway/Plasma hosts): false = Caps is Hyper (hold) / Esc (tap) for everyone; true = normal Caps except while a keydCapsHyperUsers user owns seat0's active session, plus the keyd-caps@on/off panel toggle for keydCapsToggleUsers (AINF-610)
    keydCapsHyperUsers = [ ]; # with keydCapsPerSession: users whose active session gets Caps = Hyper/Esc
    keydCapsToggleUsers = [ ]; # with keydCapsPerSession: users polkit lets start keyd-caps@on/off (the Plasma widget, plasmaKeydCapsWidgetEnable)
    webcamControlsDevice = ""; # Stable node, e.g. "/dev/v4l/by-id/usb-046d_HD_Pro_Webcam_C920_...-video-index0"
    webcamControlsIdVendor = ""; # USB vendor id for the udev match (e.g. "046d")
    webcamControlsIdProduct = ""; # USB product id for the udev match (e.g. "082d")
    webcamControlsSettings = ""; # v4l2-ctl --set-ctrl string, e.g. "brightness=136,contrast=35"

    # xHCI watchdog: rebind a controller the kernel declared dead ("HC died"), system/hardware/xhci-watchdog.nix
    xhciWatchdogEnable = false;
    xhciWatchdogMaxResets = 3; # per controller per window, then give up until reboot
    xhciWatchdogWindowSec = 3600;
    xhciWatchdogNoAutosuspendDevices = [ ]; # "vid:product string" (udev glob ok) whose runtime autosuspend is pinned off (udev power/control=on)

    # USB wake guard: listed devices may not wake the machine (power/wakeup=disabled before each sleep) + log the waking IRQ, system/hardware/usb-wake-guard.nix
    usbWakeGuardEnable = false;
    usbWakeGuardNoWakeDevices = [ ]; # "vid:pid", lowercase hex

    # Network bonding (LACP link aggregation)
    networkBondingEnable = false; # Enable network bonding (requires switch LAG configuration)
    networkBondingMode = "802.3ad"; # Bonding mode: "802.3ad" (LACP), "balance-rr", "active-backup", etc.
    networkBondingInterfaces = []; # List of interfaces to bond (e.g., ["enp11s0f0" "enp11s0f1"])
    networkBondingInterfaceMacs = {}; # Rename NICs by permanent MAC: { tengbe0 = "aa:bb:…"; } (names immune to PCI renumbering)
    networkBondingDhcp = true; # Use DHCP for bond interface
    networkBondingStaticIp = null; # Static IP config: { address = "192.168.8.96/24"; gateway = "192.168.8.1"; }
    networkBondingLacpRate = "fast"; # LACP rate: "fast" (1s) or "slow" (30s)
    networkBondingMiimon = "100"; # Link check interval in milliseconds
    networkBondingXmitHashPolicy = "layer3+4"; # Hash policy: "layer2", "layer3+4", "encap3+4"
    networkBondingVlans = []; # VLAN overlays on bond: [{ id = 20; name = "storage"; address = "192.168.20.96/24"; }]
    networkBondingRingBufferSize = null; # NIC ring buffer size (e.g., 4096). null = driver default. Max depends on NIC (typically 8192 for Intel 82599).
    # Pin the bond's MAC. Left empty the kernel invents a NEW random one every
    # time the bond is (re)created, which changes the DHCP client-id, so the
    # server hands out a DIFFERENT address and every TCP connection using the
    # old one dies. Set it to the permanent MAC of the first slave so the lease
    # (and any reservation keyed on it) is stable. NetworkManager only.
    networkBondingMacAddress = ""; # "" = kernel-assigned random MAC; else e.g. "90:e2:ba:a5:69:84"

    # === Wake-on-LAN (magic-packet listener) ===
    # Persist WoL arming on a dedicated NIC so the host can be woken from S3/S5
    # by a magic packet (e.g. pfSense as the LAN-side sender). See system/hardware/wol.nix.
    wolEnable = false;         # Enable WoL persistence for wolInterface
    wolInterface = "eno1";     # WoL-capable NIC, wired to the LAN
    wolStaticIp = "";          # "" = IP-less listener; else e.g. "192.168.8.99/24"
    # Link stability on the WoL NIC. Every carrier flap makes NetworkManager
    # reconfigure and tailscaled log "LinkChange: major, rebinding", which tears
    # down the DERP tunnel and kills long-lived TCP sessions on OTHER interfaces
    # (Minecraft, SSH). Cheapest cure is to stop the NIC flapping in the first
    # place; both settings are re-applied on resume because the PHY resets in S3.
    wolDisableEee = false;     # Turn off Energy Efficient Ethernet (classic r8169 flapper)
    wolAdvertise = "";         # "" = leave autoneg alone; else ethtool mask, e.g. "0x020" = 1000baseT/Full only

    # === Local LLM inference server (llama.cpp / llama-server, Vulkan) ===
    # OpenAI-compatible endpoint on the local GPU. Bound to host + opened only on
    # tailscale0. Manual-start by default so it doesn't hold VRAM during gaming.
    # See system/app/llama-server.nix.
    llamaServerEnable = false;
    llamaServerHost = "0.0.0.0";                           # firewall restricts exposure to tailscale0
    llamaServerPort = 8090;                                # public (socket) port
    llamaServerInternalPort = 8091;                        # backend port (localhost only)
    llamaServerIdleTimeout = "15min";                      # stop backend + free VRAM after this idle; "infinity" = keep loaded until sleep/stop (a loaded idle 3090 draws the same 7.5 W as an empty one, measured 2026-10-14)
    llamaServerModelHfRepo = "ggml-org/gpt-oss-20b-GGUF";  # auto-downloaded via -hf on first start
    llamaServerModelHfFile = "";                           # optional QUANT TAG for -hf repo:TAG, e.g. "Q4_K_M" — NOT a filename: passing "Model-Q4_K_M.gguf" makes llama.cpp report "no GGUF files found in repository". "" = repo default
    llamaServerModelFile = "";                             # absolute GGUF path under /var/lib/llama-server; replaces -hf when set (pre-downloaded models, e.g. gated repos)
    llamaServerBackend = "vulkan";                         # "vulkan" (nix llama-cpp, AMD) | "docker-cuda" (llama.cpp's CUDA image via CDI, NVIDIA — Vulkan on NVIDIA prefills at 48 tok/s, CUDA at 1326, measured 2026-10-13)
    llamaServerDockerImage = "ghcr.io/ggml-org/llama.cpp@sha256:6bbf1bd33f7f5e12bbeb6d6f08c1df30367bb03727521bc222e286ee083eb5e3";  # server-cuda (= server-cuda12) b13043, resolved 2026-12-08 (AINF-659; was b11580 c4348afb… 2026-10-13); Qwen4 needs >= b12969; bump the digest by hand
    llamaServerCtxSize = 16384;                            # TOTAL context, split across slots (-c 131072 -np 2 -> 65536 per slot, measured NAS 2026-10-14)
    llamaServerParallelSlots = null;                       # -np; null = llama.cpp default (4). 1 for a single agent client. Qwen3.8-27B KV: 64 KB/token f16, 32 KB q8_0 (measured 2026-10-14: 256k f16 = 16 GB, OOM on the 24 GB card)
    llamaServerGpuLayers = 999;                            # offload all layers to GPU
    llamaServerApiKey = "";                                # legacy literal; leaks into the store AND `ps` — prefer llamaServerApiKeySecret
    llamaServerApiKeySecret = "";                          # attribute NAME in secrets/domains.nix; resolved at activation into a 0400 file passed via LoadCredential
    llamaServerExtraArgs = [ "--jinja" ];                  # --jinja enables the tool-calling chat template
    llamaServerModelAlias = "";                            # -a: the model id /v1/models lists (clients like OpenCode store this id); "" = the GGUF path
    llamaServerChatTemplateFile = null;                    # nix path to a .jinja that overrides the GGUF's template (--chat-template-file). Qwen3.8's embedded template raises on a system message after turn 1, and Claude Code 2.1.296 sends its "# Environment" block exactly like that
    llamaServerOpenFirewallTailscale = true;               # open the port only on tailscale0
    llamaServerVramBusyBytes = 5368709120;                 # gaming VRAM guard: refuse to load if GPU already uses > this (5 GiB)
    llamaServerRouter = false;
    llamaServerSwitchGraceSeconds = 300;                   # router: a request for ANOTHER model waits while the loaded one was used within this many seconds (gate.py)                             # router mode: one llama-server, model = the request's `model` (aiPresets names), --models-max 1
    llamaServerKvType = "";                                # -ctk/-ctv type ("" = f16); q8_0/q4_0 need -fa on. Presets override it
    # NAS 3090 preset manager (system/app/ai-presets.nix; needs llamaServerEnable):
    # `ai preset list|status|set|sync`, GET /status on tailscale0, sudo rule for `ai preset set`.
    aiPresetsEnable = false;
    aiPresets = { };                                       # name -> { label short vramEst model ctx slots kv alias template extra }
    aiPresetsDefault = "off";
    aiPresetsStatusPort = 8093;
    nasAiWidgetEnable = false;                             # Waybar custom/nas-llm + rofi switcher for the NAS presets above (DESK, LAPTOP_X13)
    # On-demand Whisper English subtitles on the NVIDIA card (system/app/whisper-subs.nix; needs nvidiaContainerToolkitEnable).
    # Producers drop `.req` files into <queue>/spool; an hourly unit runs them 17-23 h (manual requests any time), deferring to any loaded LLM.
    whisperSubsEnable = false;
    whisperSubsQueueDir = "";                              # spool/ done/ failed/ live here (producer creates spool/)
    whisperSubsMediaRoot = "";                             # requests must resolve under this host dir
    whisperSubsContainerPrefix = "";                       # producer's path prefix (subtitle-check container: "/data/") ...
    whisperSubsHostPrefix = "";                            # ... and its host equivalent
    whisperSubsModelsDir = "/var/lib/whisper/models";
    whisperSubsMaxPerRun = 8;                              # videos per GPU batch (~20-60 s each)
    whisperSubsLlamaRecentSeconds = 1800;                  # defer while the loaded LLM answered within this many seconds
    whisperSubsSchedule = "*-*-* 17..22:20:00";           # OnCalendar for automatic runs (last start 22:20, done before the 23:00 sleep)
    whisperSubsWindowStartHour = 17;                       # automatic runs only in [start, end) — manual requests ignore it
    whisperSubsWindowEndHour = 23;

    # === Local LLM inference server (Ollama, ROCm) ===
    # The alternative backend to llamaServer above; the two share port 8090 and
    # an assertion refuses to enable both. Ollama is the one that serves BOTH
    # /v1/chat/completions (LiteLLM) and /api/chat (SecondBrain's ollama4j
    # client, which is the only endpoint that mod can be pointed at).
    # See system/app/ollama-server.nix.
    ollamaServerEnable = false;
    ollamaServerHost = "0.0.0.0";                          # firewall restricts exposure to tailscale0
    ollamaServerPort = 8090;                               # same port as llamaServer, so the VPS wake proxy and LiteLLM need no change
    ollamaServerModel = "gpt-oss:20b";                     # Ollama naming, NOT the HF repo path llama.cpp used
    ollamaServerKeepAlive = "15m";                         # unload the model (free VRAM) after this idle
    ollamaServerCtxSize = 8192;                            # context window
    ollamaServerVisibleDevices = "0";                      # discrete card only — Ollama also enumerates the CPU's iGPU
    # --- OpenCode (coding agent) — consumed by user/app/opencode/opencode.nix ---
    openCodeOllamaUrl = "http://127.0.0.1:8090/v1";        # the local Ollama, NOT the LiteLLM gateway
    # Writable overlay OpenCode merges ON TOP of the Nix-generated config, so the
    # rofi menu can change the default model without the store file being
    # writable. Path is relative to $HOME; read by BOTH user/app/opencode and
    # the waybar module, which is why it lives here and not in either.
    openCodeRuntimeConfigRel = ".local/state/opencode/model.json";
    openCodeDefaultModel = "";                             # "ollama/<id>" the TUI and `opencode run` start on; "" = ask every time
    openCodeModels = [ ];                                  # [{ id = "gpt-oss:20b"; label = "..."; contextLimit = 8192; outputLimit = 4096; }] — id must match /v1/models exactly; BOTH limits are required or OpenCode refuses to start
    openCodeExtraProviders = [ ];                          # more OpenAI-compatible endpoints, e.g. the NAS 3090: [{ id = "nas"; name = "NAS 3090 (llama.cpp)"; baseURL = "http://100.64.0.1:8090/v1"; models = [ { id; label; contextLimit; outputLimit; } ]; }] — model ref becomes "<id>/<model id>"
    openCodeExternalProviders = [ ];                       # cloud providers (models.dev ids, e.g. "deepseek") reachable through the `opencode-external` sandbox wrapper (and the deepseek launchers); [] = no wrapper. Plain `opencode` is limited to ollama + openCodeExtraProviders (+ deepseek when deepseekLaunchersEnable, usable only with the key that opencode-deepseek exports)
    openCodeExternalDefaultModel = "";                     # "<provider>/<model>" opencode-external starts on
    deepseekLaunchersEnable = false;                       # `opencode-deepseek` + `claude-deepseek`, NOT sandboxed: same access as plain opencode/claude (needs openCodeEnable and "deepseek" in openCodeExternalProviders; key: `opencode-external auth login deepseek`, read from its DB)
    deepseekMainModel = "deepseek-v4-pro";                 # DeepSeek model id (api.deepseek.com/models) for the main agent and subagents
    deepseekSmallModel = "deepseek-flash";                 # titles/summaries (OpenCode small_model) and Claude Code's haiku slot
    ollamaServerBackend = "rocm";                          # "rocm" | "vulkan". On RDNA4 vulkan is both FASTER and honest about free VRAM — measured figures in system/app/ollama-server.nix
    ollamaServerOpenFirewallTailscale = true;              # open the port only on tailscale0
    ollamaServerVramNeededBytes = 6442450944;              # GAMING BACKSTOP only (6 GiB free), NOT "does the model fit". See the long note in system/app/ollama-server.nix
    ollamaServerMaxLoadedModels = 1;                       # never hold two models in VRAM at once — with a 12 GiB villager model and a 12 GiB agent model, two resident would overcommit a 16 GiB card
    ollamaServerUseUnstable = true;                        # take ollama from pkgs-unstable: nixpkgs-stable ships 0.21.1 and Qwen3.8 needs >= 0.32.12 (hybrid Gated-DeltaNet)
    ollamaServerGpuOverheadBytes = 0;                      # VRAM Ollama must pretend is already taken. Its fitter trusts ROCm's "free", which ignores every other process on the card — see the crash note in system/app/ollama-server.nix
    ollamaServerExtraModels = [ ];                         # additional library models to fetch with `ollama-pull`, e.g. [ "qwen3.5:9b" ]
    # --- VRAM eviction (AINF: desktop VRAM reclaim before a model load) ---
    # Read amdgpu's debugfs `amdgpu_evict_vram` so the compositor's COLD buffers
    # move to GTT (system RAM) and a model loads against a near-empty card. The
    # desktop pulls its hot working set straight back; measured on DESK
    # 2026-09-02: 1250 -> 104 MiB, and only 722 MiB came back with a model up.
    # amdgpu-only: the module gates this on gpuType == "amd" and asserts if a
    # profile sets it otherwise, because no other driver exposes the handle.
    ollamaServerEvictVram = false;                         # master switch for llama-evict + its hooks
    ollamaServerEvictThresholdBytes = 1073741824;          # below this much VRAM used there is nothing worth reclaiming — skip. Tracks the DESKTOP's footprint (monitors x resolution), not the card's size, so it is the one value worth revisiting per machine
    ollamaServerEvictCeilingPercent = 25;                  # above this share of the card, something BIG holds it (a model mid-load, a game that never took the lock) — never evict. A percentage so an 8/16/24 GiB card needs no tuning. See the GTT note in system/app/ollama-server.nix
    ollamaServerEvictMinCardBytes = 2147483648;            # refuse to touch a card smaller than this: an APU-only box (LAPTOP_X13 is gpuType "amd" with no dGPU) would otherwise have its desktop evicted out of the only memory it has
    ollamaServerEvictMaxGpuBusyPercent = 10;               # refuse to evict when the card is already this busy. WEAK heuristic: measured on DESK, vkcube read 13% and an eviction started at that level still livelocked. It catches a pinned card, not a merely-drawing one
    ollamaServerEvictOnOllamaStart = false;                # OPT-IN hook: run an eviction whenever ollama.service starts. Off because that moment is not guaranteed to be a quiet desktop
    ollamaServerEvictTimerSec = 0;                         # 0 = NO periodic timer (the default), same reason as above. Set e.g. 1800 to opt in.
    ollamaServerEvictTimeoutSec = 60;
    # --- VRAM peak sampler ---
    # Every VRAM figure taken by hand in this repo is a snapshot of a STATIONARY
    # desktop, which is the most favourable reading available rather than a
    # representative one — switching workspaces alone moves it hundreds of MiB
    # as sway faults each workspace's buffers back in. This samples over time,
    # keeps the peak PER COMPOSITOR, and dumps the per-process breakdown at each
    # new peak, so swayUseSwayfx can be judged on two distributions over the
    # same real workload instead of two lucky moments. Read with `vram-report`.
    vramSamplerEnable = false;
    vramSamplerIntervalSec = 5;
    vramSamplerMaxLines = 120000;                          # ~7 days at 5 s before the log halves                      # caps how long the opt-in hook can delay ollama.service. It does NOT stop the kernel-side migration, which runs to completion regardless
    # Models BUILT here from a Modelfile, so sampling defaults and context live
    # in the repo instead of in each caller. Each entry:
    #   { name = "qwen3.8-agent";                  # the alias callers ask for
    #     from = "hf.co/unsloth/Qwen3.8-27B-GGUF:UD-IQ3_S";
    #     parameters = { num_ctx = 16384; temperature = 0.7; };
    #     system = "";                             # optional SYSTEM block
    #   }
    # `ollama-pull` runs `ollama create` for each; FROM may be a library model,
    # a local .gguf path, or an hf.co/<user>/<repo>:<QUANT> reference.
    ollamaServerCustomModels = [ ];

    # === Wake-and-wait proxy (runs on an always-on host, e.g. VPS) ===
    # Apps point at this proxy; it wakes DESK via pfSense WoL if asleep, waits,
    # then forwards to DESK's llama socket. See system/app/llama-wake-proxy.nix.
    llamaWakeProxyEnable = false;
    llamaWakeProxyListenAddress = "127.0.0.1";             # VPS sets its Tailscale IP (100.64.0.6)
    llamaWakeProxyListenPort = 8090;
    llamaWakeProxyTargetHost = "100.64.0.5";               # DESK Tailscale IP
    llamaWakeProxyTargetPort = 8090;
    llamaWakeProxyPfsenseApiUrl = "https://100.64.0.7";    # pfSense REST API (Tailscale) — sends the magic packet
    llamaWakeProxyWolInterface = "lan";                    # pfSense interface DESK is connected to
    llamaWakeProxyWolMac = "";                             # DESK eno1 MAC (set in profile)
    llamaWakeProxyApiKeyFile = "/etc/secrets/pfsense-wol-key"; # out-of-band root-only x-api-key file
    llamaWakeProxyWakeTimeoutSec = 120;                    # max wait for DESK to wake + rejoin tailnet

    # === LiteLLM gateway (hosted models; OpenAI-compatible front door) ===
    # One place for provider keys, fallbacks and the model choice. Consumers
    # (MCA villagers, akucraft-bot /ask) only ever see an alias from
    # litellmModels. See system/app/litellm.nix — read the ACL warning there
    # before opening the port. Hard spend ceiling = the provider PREPAID
    # BALANCE, not a LiteLLM budget (no Postgres needed).
    litellmEnable = false;
    litellmHost = "127.0.0.1";        # VPS sets its Tailscale IP: the rootless minecraft container cannot reach the host's 127.0.0.1
    litellmPort = 4711;               # NOT litellm's default 4000: rpc.statd (NFS) commonly holds 4000-4002, and litellm silently binds a different port instead of failing — which would make the firewall rule open someone else's service
    litellmOpenFirewallTailscale = false;  # open the port on tailscale0 only (never on the guest ACL)
    litellmMasterKeySecret = "litellmMasterKey"; # attribute NAME in secrets/domains.nix; the bearer token consumers send
    litellmProviders = [ ];           # [{ envVar = "DEEPSEEK_API_KEY"; secret = "deepseekApiKey"; }] — materialised into a 0400 env file at activation
    litellmModels = [ ];              # [{ name = "alias"; model = "openai/<id>"; apiBase = "https://..."; envVar = "DEEPSEEK_API_KEY"; }] — use the generic openai/ passthrough, not provider-specific names (packaged litellm lags upstream)
    litellmFallbacks = { };           # { alias = [ "backup-alias" ]; }
    litellmLogMessages = false;      # ⚠️ log FULL prompts and replies to the journal — every villager conversation AND every player /ask, no per-model switch. Debugging only; turn it off again
    litellmNumRetries = 2;
    litellmTimeout = 20;              # seconds; a villager waiting longer than this is already a broken experience

    # Service defaults
    havegedEnable = true; # Can disable on modern kernels (5.4+) where it's redundant
    fail2banEnable = true; # Can disable for systems behind firewall
    fail2banGiteaJailEnable = false; # Enable Gitea jail (requires /var/log/gitea/gitea.log)
    fail2banNginxAccessLogJails = false; # nginx-botsearch + nginx-scanner read /var/log/nginx/access.log (polling); needs nginx writing that file or fail2ban won't start
    fail2banRecidiveEnable = false; # recidive jail: 3 bans in 1d → all ports banned for 1w
    fail2banExtraIgnoreIP = [ ]; # host-specific ignoreIP entries (e.g. the host's own public IP)
    fail2banIgnoreWgPeerEndpoint = null; # { interface = "wg0"; allowedIp = "172.26.5.1/32"; } → ignore the current endpoint of that WG peer (dynamic home WAN IP)
    # AINF-470: nixos-fw trusts tailscale0/wg0, so every DB port bound to 0.0.0.0 is open to the whole tailnet
    # (headscale ACL = group:family -> *) and to everything routed over wg0. When true, profiles/vps/base.nix
    # inserts, ahead of the trusted-interface accepts: accept firewallTailnetDbAllowFrom on tailscale0, refuse the
    # rest of tailscale0 and all of wg0 for firewallTailnetDbPorts. false = no restriction (behaviour before AINF-470).
    # Rootless-docker clients are unaffected: slirp4netns delivers container->10.0.2.2 on the host's lo as 127.0.0.1 (measured 2026-10-23).
    extraHosts = ""; # extra /etc/hosts lines for this machine only (system/security/blocklist.nix), e.g. "100.64.0.5 myhost.lan"
    firewallTailnetDbRestrict = false;
    firewallTailnetDbAllowFrom = [ ]; # IPv4 tailnet addresses that keep DB access (DBeaver, postgres MCP)
    firewallTailnetDbPorts = [ 5432 6432 3306 6379 ];
    # AINF-499: MariaDB account hosts created for every mariadbServerUsers entry (plus 'localhost').
    # [ "%" ] = any host (firewall decides); the VPS uses [ "127.0.0.1" ] ++ firewallTailnetDbAllowFrom.
    mariadbServerUserHosts = [ "%" ];
    # AINF-494: rootless docker (slirp4netns) delivers container→host traffic as 127.0.0.1, so every
    # 127.0.0.1-only service (Prometheus admin API, Vaultwarden /admin, Grafana, Headscale, exporters)
    # was reachable from any container. slirp4netns runs as the docker user, so an OUTPUT rule with
    # `-m owner --uid-owner <user>` on lo catches exactly that traffic (and that user's own shell —
    # use sudo for local curls). Ports to refuse for that uid on loopback; [] = off.
    firewallContainerLoopbackBlockPorts = [ ];
    firewallLoopbackNginxOnlyPorts = [ ]; # loopback ports only the nginx uid may connect to (backends that trust a proxy header, AINF-565)
    secnewsInventoryEnable = false; # AINF-533: secnews-inventory (read-only inventory + per-day run lock) for the security news pipeline
    secnewsInventoryKeys = [ ]; # pipeline keys of DESK/X13, each with from="<tailnet IP>"; forced to secnews-inventory
    secnewsClaimEnable = false; # this host keeps the per-day run locks (VPS_PROD)
    secnewsPipelineEnable = false; # DESK/X13: the daily pipeline user timer
    secnewsFallbackEnable = false; # VPS: AI-free security news run when no workstation ran that day
    secnewsKnownHosts = { # public ed25519 host keys of the inventory targets, pinned on DESK/X13 (read from the hosts 2026-11-05)
      "100.64.0.1" = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIL8TToBHx5I6zSm3tGuQhyw+G/zaC8heMoD5R8LaFX1T";
      "100.64.0.6" = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMMEh6RguJcCpKhMqzfMk7xzv2R06hITIdBxfEk5Crd+";
    };
    firewallEgressObserveEnable = false; # AINF-498: LOG+count NEW public egress of the docker uid to unexpected ports (no drop)
    firewallEgressExpectedTcpPorts = [ 80 443 ];
    firewallEgressExpectedUdpPorts = [ 53 123 443 ];
    headscaleNodeExpiry = ""; # e.g. "180d" — only after the servers are tagged (AINF-496); "" = never expire
    firewallLogRefusedConnections = true; # networking.firewall.logRefusedConnections where a profile reads it (profiles/vps/base.nix)

    # Journald defaults (applied to all profiles)
    journaldMaxUse = "100M";
    journaldMaxRetentionSec = "14day";
    journaldCompress = true;
    journaldKeepFree = null;   # null = systemd default (15 % of the fs, max 4G)
    journaldMaxFileSec = null; # null = systemd default (1month); retention vacuums whole files only
    coredumpMaxUse = null;     # null = systemd default (10 % of the fs, max 4G); e.g. "1G" caps /var/lib/systemd/coredump. Container processes dump through the host systemd-coredump too (AINF-464: Immich 2×60–134 MB per night)
    coredumpStorageNone = false; # Storage=none: crashes are still logged (journal, backtrace) but no core is kept on disk (AINF-609 DESK_A: 833 memory images of another user's session sat in /var/lib/systemd/coredump); drkonqi/coredumpctl debug get nothing

    # Firewall defaults
    firewall = true;
    allowedTCPPorts = [ ];
    allowedUDPPorts = [ ];
    firewallInterfaces = { }; # → networking.firewall.interfaces, e.g. { bond0.allowedTCPPorts = [ 2049 ]; }
    firewallLogRefusedEnable = false; # true → networking.firewall.logRefusedConnections (nixpkgs default false) via system/security/firewall.nix; firewallLogRefusedConnections above is read by vps/base.nix only

    # Reverse-path filtering mode. NixOS defaults to STRICT: a packet is dropped
    # unless the interface it arrived on is the one the kernel would use to
    # reach its source. Two situations here break that, and both end in traffic
    # vanishing silently BEFORE the INPUT chain, so no firewall rule and no log
    # explains it (`iptables -t mangle -L nixos-fw-rpfilter -nv` is where the
    # drop count shows up):
    #
    #  1. Two interfaces in the SAME subnet (DESK: eno1 + bond0 on
    #     192.168.8.0/24; X13: dock ethernet + wifi). Anything arriving on the
    #     one that does not own the best route is dropped.
    #  2. Tailscale with accept-routes ON, when a peer advertises the LAN you
    #     are physically plugged into. tailscaled's `ip rule` 5270 sends the
    #     reverse lookup to table 52 FIRST, which then answers "192.168.8.0/24
    #     dev tailscale0" -- so every packet from a LAN neighbour looks
    #     spoofed. This also kills Tailscale's own LAN discovery probes, which
    #     is why two machines on the same switch end up relayed over DERP.
    #
    # "loose" accepts the packet when the source is reachable via ANY
    # interface, which is the documented fix for both. Off by default: single
    # -homed servers keep the stricter check.
    firewallReversePathLoose = false;
    # Scoped alternative to loose: packets from these sources arriving on this interface skip
    # the strict rpfilter (RETURN at the top of nixos-fw-rpfilter), every other interface stays
    # strict. [{ interface; sources = [ cidr ]; }]. For a public-facing host where "loose" would
    # also disable the anti-spoof check on the WAN interface.
    firewallReversePathExempt = [ ];

    # Drive defaults
    mount2ndDrives = false;
    # Disk defaults - all disabled by default, profiles enable as needed
    # disk1: generic LUKS+ext4 slot. The old /mnt/2nd_NVME occupant was wiped
    # 2026-09-13 (given back to Windows); no profile enables this slot now.
    disk1_enabled = false;
    disk1_name = "/mnt/DATA_LUKS";
    disk1_device = "/dev/mapper/DATA_LUKS";
    disk1_fsType = "ext4";
    disk1_options = [
      "nofail"
      "x-systemd.device-timeout=3s"
    ];
    disk2_enabled = false;
    disk2_name = "/mnt/DATA_SATA3";
    disk2_device = "/dev/disk/by-uuid/B8AC28E3AC289E3E";
    disk2_fsType = "ntfs3";
    disk2_options = [
      "nofail"
      "x-systemd.device-timeout=3s"
    ];
    disk3_enabled = false;
    disk3_name = "/mnt/NFS_media";
    disk3_device = "192.168.20.200:/mnt/ssdpool/media";
    disk3_fsType = "nfs4";
    disk3_options = [
      "nofail"
      "x-systemd.device-timeout=5s"
    ];
    # disk4 (emulators) and disk5 (library) deprecated — TrueNAS datasets removed,
    # data lives exclusively on VPS. No profile should enable these. See IAKU-247.
    disk4_enabled = false;
    disk4_name = "/mnt/NFS_emulators";
    disk4_device = "vps-prod:/home/akunito/romm-library";  # VPS Tailscale hostname
    disk4_fsType = "nfs4";
    disk4_options = [
      "nofail"
      "x-systemd.device-timeout=5s"
    ];
    disk5_enabled = false;
    disk5_name = "/mnt/NFS_library";
    disk5_device = "vps-prod:/home/akunito/calibre-library";  # VPS Tailscale hostname
    disk5_fsType = "nfs4";
    disk5_options = [
      "nofail"
      "x-systemd.device-timeout=5s"
    ];
    disk6_enabled = false;
    disk6_name = "/mnt/DATA";
    disk6_device = "/dev/disk/by-uuid/48B8BD48B8BD34F2";
    disk6_fsType = "ntfs3";
    disk6_options = [
      "nofail"
      "x-systemd.device-timeout=3s"
    ];
    disk7_enabled = false;
    disk7_name = "/mnt/EXT";
    disk7_device = "/dev/disk/by-uuid/b6be2dd5-d6c0-4839-8656-cb9003347c93";
    disk7_fsType = "ext4";
    disk7_options = [
      "nofail"
      "x-systemd.device-timeout=5s"
    ];
    disk8_enabled = false;
    disk8_name = "/mnt/NFS_Backups";
    disk8_device = "192.168.20.200:/mnt/ssdpool/workstation_backups";
    disk8_fsType = "nfs4";
    disk8_options = [
      "nofail"
      "x-systemd.device-timeout=5s"
    ];
    disk9_enabled = false;
    disk9_name = "/mnt/NFS_downloads";
    disk9_device = "192.168.20.200:/mnt/extpool/downloads";
    disk9_fsType = "nfs4";
    disk9_options = [
      "nofail"
      "x-systemd.device-timeout=5s"
    ];
    # Group/mode pinned on dirs of an ntfs3 volume after it mounts (system/hardware/drives.nix, AINF-715).
    # [ { mount = "/mnt/X"; path = "/mnt/X/dir"; user = "u"; group = "g"; mode = "0750"; } ]; applied in list order,
    # so put the volume root (path = mount) first.
    drivePermFixups = [ ];

    # NFS defaults
    nfsServerEnable = false;
    # POSIX ACLs granting several host uids full access to an exported tree (system/hardware/nfs_server.nix).
    # [ { dataset = "pool/ds"; path = "/mnt/..."; uids = [ 1000 100999 ]; } ]; dataset gets acltype=posix.
    nfsShareAcls = [ ];
    nfsExports = ''
      /mnt/example   192.168.8.90(rw,sync,insecure,all_squash,anonuid=1000,anongid=1000) 192.168.8.91(rw,sync,insecure,all_squash,anonuid=1000,anongid=1000)
      /mnt/example2  192.168.8.90(rw,sync,insecure,all_squash,anonuid=1000,anongid=1000) 192.168.8.91(rw,sync,insecure,all_squash,anonuid=1000,anongid=1000)
    '';
    # Userspace NFSv3 server (unfs3): for paths knfsd cannot export (WSL drvfs/9p).
    unfs3Enable = false;
    unfs3Exports = [ ]; # absolute paths
    unfs3Port = 2049; # NFS + MOUNT, TCP
    unfs3ReadOnly = true;
    unfs3Interfaces = [ ]; # firewall interfaces to open the port on
    unfs3Ipv4Proxy = false; # front unfsd (IPv6 sockets only) with an AF_INET listener — needed behind WSL's localhost relay
    nfsClientEnable = false;
    nfsMounts = [ ];
    # NOTE: there is no nfsUnmountUnreachable flag any more. Lazily unmounting a
    # share whose server stopped answering is now unconditional for every NFS
    # client (system/hardware/nfs_client.nix) — it is a safety net, not a feature.
    nfsAutoMounts = [ ];

    # SSH defaults
    sshPort = 22; # SSH port (used by sshd, fail2ban, and firewall)
    authorizedKeys = [ ];
    sshHostsManaged = false; # Enable Nix-managed ~/.ssh/config (shared SSH host definitions)

    sshVpnOnly = false; # When true, SSH port is NOT opened in public firewall (VPN interfaces only)

    # SSH hardening (SEC-SSH-001 + SEC-SSH-002) — stricter settings for public-facing servers
    sshKnownHosts = { }; # programs.ssh.knownHosts: { desk = { hostNames = [ "100.64.0.5" ]; publicKey = "ssh-ed25519 …"; }; }
    sshHardenEnable = false; # Enable SSH hardening (MaxAuthTries, ciphers, timeouts)
    sshMaxAuthTries = 3; # Default 6 — reduce brute-force window
    sshLoginGraceTime = 30; # Default 120s — reduce idle pre-auth connection window
    sshClientAliveInterval = 300; # Disconnect idle sessions after interval × count
    sshClientAliveCountMax = 3; # 300s × 3 = 15min idle timeout

    # Printer defaults
    servicePrinting = false;
    networkPrinters = false;
    sharePrinter = false;

    # Scanner defaults
    serviceScannerEnable = false;

    # Power management defaults
    iwlwifiDisablePowerSave = false;
    TLP_ENABLE = false;
    PROFILE_ON_BAT = "low-power";
    PROFILE_ON_AC = "performance";
    WIFI_PWR_ON_AC = "off";
    WIFI_PWR_ON_BAT = "on";
    # USB autosuspend (TLP). Default on (1). Set 0 on machines with a USB dock /
    # USB-ethernet adapter where autosuspend causes the dock to reset and the
    # NIC to drop (e.g. LAPTOP_X13 on a Thunderbolt dock).
    USB_AUTOSUSPEND = 1;
    # Battery charge thresholds (default: full charge)
    START_CHARGE_THRESH_BAT0 = 95;
    STOP_CHARGE_THRESH_BAT0 = 100;
    # CPU Energy Performance Policy (default: balance performance/power)
    CPU_ENERGY_PERF_POLICY_ON_AC = "performance";
    CPU_ENERGY_PERF_POLICY_ON_BAT = "power";
    # CPU Scaling Governor (default: powersave is usually best for modern Intel CPUs)
    CPU_SCALING_GOVERNOR_ON_AC = "performance";
    CPU_SCALING_GOVERNOR_ON_BAT = "powersave";

    INTEL_GPU_MIN_FREQ_ON_AC = 300;
    INTEL_GPU_MIN_FREQ_ON_BAT = 300;
    LOGIND_ENABLE = true;
    lidSwitch = "ignore";
    lidSwitchExternalPower = "ignore";
    lidSwitchDocked = "ignore";
    powerKey = "ignore";
    MEM_SLEEP_ON_AC = "deep";
    MEM_SLEEP_ON_BAT = "deep";
    powerManagement_ENABLE = false;
    power-profiles-daemon_ENABLE = false;

    # Performance profile flags (for io-scheduler.nix and performance.nix)
    # Enable ONE of these based on hardware type - they are mutually exclusive
    enableDesktopPerformance = false; # Aggressive settings for maximum performance on desktop systems
    enableLaptopPerformance = false;  # Conservative settings for battery life while maintaining responsiveness

    # Suspend/resume debug instrumentation (logs timestamps, battery, network state)
    suspendDebugEnable = false;

    # Feature flags defaults
    starCitizenModules = false;
    starcitizenEnable = false;
    protongamesEnable = false;
    gamemodeEnable = false; # Enable GameMode for performance optimization during gaming
    nolvusEnable = false; # Nolvus Skyrim modlist: FHS env for the Linux dashboard, nix-ld libs for Fluorine Manager, /Nolvus short-path link — system/app/nolvus.nix
    nolvusDashboardDir = ""; # Where the dashboard release tarball is extracted (the `nolvus-dashboard` launcher runs it from there)
    nolvusInstanceDir = ""; # Nolvus instance dir (STOCK GAME, MODS, TOOLS); non-empty → /Nolvus symlink to it (MAX_PATH)
    sharedGamesEnable = false; # AINF-623: shared game library dir (group gamers, perms timer, /Games link) — system/app/shared-games.nix
    sharedGamesDir = "/home/games"; # where shared games live (same fs as /home: moving a game in is a rename)
    sharedGamesUsers = [ ]; # members of the gamers group
    sharedSteamLibraryEnable = false; # AINF-624: <sharedGamesDir>/SteamLibrary as an extra Steam library for every gamers user (per-user compatdata/shadercache via bind in Steam's bwrap) — system/app/shared-steam-library.nix + user/app/games/steam-shared-library.nix; needs sharedGamesEnable + steamPackEnable
    kernelRareNetProtoBlacklist = false; # AINF-709: system/security/rare-net-protocols.nix, no module autoload for tipc/sctp/l2tp/rds/kcm/smc/can/atm/... (blacklist + install false; vsock kept)
    gameIsolationEnable = false; # AINF-709: third-party Windows games run as the unprivileged user `games` in a bwrap sandbox built from an empty root (system/app/game-isolation.nix): Lutris linux runner -> games-run <slug>; polkit/system-bus deny, private PulseAudio bridge, offline unless the game opts in
    gameIsolationUid = 2900; # fixed uid/gid of `games`: below DynamicUser (61184) and every subuid range (akunito's rootless docker maps 100000+)
    gameIsolationImageGB = 150; # size of the sparse ext4 image mounted at /home/games (prefixes, overlay uppers, saves; installs stay on the NTFS lowers). Fixed size instead of a btrfs quota: simple quotas would set an incompat flag on the owner's home fs
    gameIsolationGames = { }; # { <slug> = { dir = "/mnt/…/Game"; exe = "Game.exe"; proton = null|"ge11"|"umu11"; network = false; args = [ ]; env = { }; dllOverrides = [ "winmm=n,b" ]; preload = "<path in the sandbox home>"; gameId = "umu-0"; }; }
    gameIsolationVolumeRoots = [ ]; # NTFS volume roots the game dirs live under: games-grant gives the games uid x on every parent up to the root and r-X (+default) on the game dir
    gameIsolationPadIds = [ ]; # "vvvv:pppp" pads whose evdev/js nodes go to group games-pads (never a blanket joystick rule: Keychron keyboards expose joystick nodes)
    gameIsolationSavesSyncEnable = false; # sandboxed system unit syncing /home/games/sandbox-home/GameSaves with its OWN NAS hub (needs the key in gameSavesHubKeys.<hub> on NAS_PROD)
    gameIsolationSavesHub = ""; # hub name for the games user (must differ from the human's gameSavesSyncHub)
    gameSavesHubEnable = false; # AINF-579: NAS hub for ~/GameSaves sync (system/app/gamesaves-hub.nix): sandboxed Unison server per hub
    gameSavesHubDir = "/mnt/ssdpool/workstation_backups/game-saves"; # hub root on the NAS; clients read the same value to build their remote path
    gameSavesHubKeys = { }; # { <hub> = [ "from=\"<tailnet IP>\" ssh-ed25519 … gamesaves-<hub>@<host>" ]; } — client keys, each pinned to its hub
    sambaEnable = false;
    sunshineEnable = false;
    # Whether Sunshine STARTS with the session. Off everywhere by default:
    # sunshineEnable only installs it and opens its ports, and the host is
    # started by hand (`systemctl --user start sunshine`) when a stream is
    # actually wanted. Applies to every session type -- the NixOS module's
    # graphical-session hook (Plasma, GNOME) and the Sway user unit both
    # read this flag.
    sunshineAutoStart = false;
    wireguardEnable = false;
    stylixEnable = false;
    xboxControllerEnable = false;
    joycondEnable = false; # Joy-Con controller support (joycond daemon + hid_nintendo)
    appImageEnable = false;
    nixLdEnable = false; # Real /lib64 loader so pre-built FHS binaries run (VS Code extensions ship their own, e.g. the Claude Code extension)
    nixLdExtraLibraries = [ ]; # Extra packages on nix-ld's library path, beyond the defaults in system/app/nix-ld.nix
    aichatEnable = false; # Enable aichat CLI tool with OpenRouter support
    nixvimEnabled = false; # Enable NixVim configuration (Cursor IDE-like experience)
    lmstudioEnabled = false; # Enable LM Studio configuration and MCP server support
    swaybgPlusEnable = false; # [DEPRECATED] Enable SwayBG+ (GUI/CLI wallpaper manager) - use waypaperEnable instead
    waypaperEnable = false; # Enable Waypaper GUI wallpaper manager (requires swwwEnable)
    swwwEnable = false; # Enable swww wallpaper manager for SwayFX (robust across reboot + HM rebuilds); disables other wallpaper owners in Sway
    nextcloudEnable = false; # Enable Nextcloud Desktop Client autostart in Sway session
    # Server URL the desktop client must use. Empty = leave whatever the client
    # has. Set it and activation re-pins the account, because this is the one
    # piece of the client that matters and the one piece nothing else describes:
    # the public host sits behind Cloudflare Access, which answers a native
    # client with a 302 it can never satisfy, so an account pointed there simply
    # stops syncing and says nothing. Use the Tailscale-only twin.
    nextcloudUrl = "";
    # GNOME Online Accounts + gnome-calendar + Waybar ICS widget (GUI login via gnome-control-center)
    # When enabled: pulls in GOA + EDS daemons (system), gnome-calendar + gnome-control-center (user),
    # and activates the "custom/gcal" Waybar module that reads EDS-cached ICS files.
    goaCalendarEnable = false;
    goaCalendarWidgetInterval = 300; # Refresh seconds for the Waybar widget
    voxtypeEnable = false; # Enable Voxtype local voice dictation (Whisper-based, hold-to-speak, Hyper+I in Sway; nixpkgs voxtype + Vulkan, see user/app/voxtype/voxtype.nix
    swayncCriticalStyleEnable = false; # user/wm/sway/session-systemd.nix: critical notifications render red in swaync (Claude router NAS/pause notices, AINF-685)
    swayPrimaryMonitor = null; # Optional: Primary monitor for SwayFX dock (e.g., "DP-1")

    # Thinkpad hardware optimizations (via nixos-hardware)
    thinkpadEnable = false; # Enable Lenovo Thinkpad hardware optimizations
    thinkpadModel = ""; # Thinkpad model (e.g., "lenovo-thinkpad-l14-intel", "lenovo-thinkpad-x280", "lenovo-thinkpad-t490")
    thinkpadConvertible = false; # 2-in-1 (Yoga): screen auto-rotation via iio-sensor-proxy (requires thinkpadEnable)
    thinkfanEnable = false; # Enable thinkfan daemon for active fan curve management (requires thinkpadEnable)

    # Thunderbolt support (bolt daemon, auto-authorization, diagnostic tools)
    thunderboltEnable = false; # Enable Thunderbolt/bolt daemon for dock and device support

    # Fingerprint reader (fprintd)
    fprintdEnable = false; # Enable fingerprint reader support

    # Firmware updates (fwupd / LVFS) — UEFI/BIOS and device firmware from Linux
    fwupdEnable = false; # Enable fwupd daemon for LVFS firmware/BIOS updates (fwupdmgr)

    # GPU-related feature flags
    amdLACTdriverEnable = false; # Enable LACT (Linux AMD GPU Control Application) for AMD GPU management
    # Mesa from the nixpkgs-unstable RECIPE, built against this profile's own
    # (stable) package set and installed only as hardware.graphics.package.
    # The unstable BINARY cannot be used on a stable base: measured 2026-10-13,
    # Mesa 26.2.4 libgallium needs GLIBC_2.43, its LLVM 21.1.8 GLIBC_2.44 and it
    # calls amdgpu_va_manager_init2 (libdrm 2.4.134 > stable 2.4.129) — RADV
    # fails to load ("version GLIBC_2.44 not found"). Overriding pkgs.mesa in an
    # overlay would rebuild the world; hardware.graphics.package does not.
    # Costs a from-source Mesa build (64 + 32 bit). Why: RDNA4 RT/perf work in
    # Mesa 26.x (Aion 2 on the RX 9070 XT) while DESK stays on nixos-25.11.
    mesaUnstableRecipeEnable = false;
    amdgpuSuspendWorkaround = false; # AINF-282: disable amdgpu runpm/bapm/aspm + pause lactd around sleep (RDNA 4 / Navi 48 SMU regression, kernel 6.17–7.0+)
    amdgpuStackPinEnable = false; # AINF-616: kernel + linux-firmware from the fixed flake input nixpkgs-amdgpu, Mesa series gated (system/hardware/amdgpu-stack-pin.nix); bump with scripts/amdgpu-stack-bump.sh
    # AINF-616 weekly check (system/app/amdgpu-pin-check.nix, VPS): one Plane ticket "[amdgpu-pin] bump recommended" for Claude when a bump is due
    amdgpuPinCheckEnable = false;
    amdgpuPinCheckCalendar = "Sat *-*-* 10:00:00"; # after the Friday VPS deploy, so the baked pins match main
    amdgpuPinCheckMaxPatchBehind = 3; # channel kernel this many patch releases ahead (same series)
    amdgpuPinCheckMaxAgeDays = 28; # pinned nixpkgs rev this old AND the channel has a newer kernel or firmware
    amdgpuPinCheckFirmwareDays = 60; # channel linux-firmware this many days newer (versions are dates)
    amdgpuPinCheckTelegram = true; # one line in the Weekly topic when a ticket is opened (not on refresh)
    amdgpuDisableIps = false; # amdgpu.dcdebugmask=0x800 (DC_DISABLE_IPS): stop DMCUB wedging on resume (RDNA 4 INBOX0 HW Lock Ack flood, kernel 7.1.x)
    amdgpuGttSizeMiB = null; # Cap amdgpu GTT (system RAM pinned by the GPU) in MiB. null = kernel default (half of RAM). Bounds how much must be evicted at suspend.
    gpuMemSamplerEnable = false; # Log AMD VRAM/GTT/MemAvailable to the journal periodically — confirms the suspend GTT ratchet stays fixed (see system/hardware/gpu-mem-sampler.nix)
    gpuMemSamplerIntervalSec = 60; # Sampling cadence in seconds

    # Display Manager feature flags
    greetdEnable = false; # Enable greetd + ReGreet (modern Wayland-native display manager)
    greetdSwayExtraConfig = ""; # Extra Sway config for greeter (e.g., output rotation/scale directives)
    sddmEnable = true; # Enable SDDM (default display manager for non-greetd profiles)
    sddmForcePasswordFocus = false; # Force password field focus (fixes multi-monitor focus issues)
    sddmBreezePatchedTheme = false; # Use patched Breeze theme with custom settings
    sddmSetupScript = null; # Custom SDDM/greetd setup script (e.g., for monitor rotation). Set to string with script content.

    # Shell feature flags
    atuinAutoSync = false; # Enable Atuin shell history cloud sync

    # Hyprland feature flags
    hyprprofilesEnable = false; # Enable hyprprofiles for Hyprland

    # Development tools feature flags
    developmentToolsEnable = false; # Enable development IDEs and cloud tools (Cursor, Claude Code, Azure CLI, etc.)
    developmentFullRuntimesEnable = false; # Enable full development runtimes (Node.js, Python, Go, Rust)
    dotnetDevEnable = false; # .NET 8 SDK + dotnet-format for building AkuWM (DESK_W11) from WSL
    claudeCodeEnable = false; # Lightweight Claude Code only (CLI + settings.json + MCP) — for headless servers like VPS
    claudeAiConnectorsDisable = false; # Claude Code never loads the account's claude.ai connectors (Gmail, Calendar, Docs): ENABLE_CLAUDEAI_MCP_SERVERS=false in the session env + settings.json env (AINF-613, DESK_A_AKU). Does not stop someone holding the OAuth token from using them
    claudeCodeVoiceEnable = false; # Claude Code voice dictation: seed "voice": {enabled, mode "hold"} into settings.json (hold needs terminal key repeat; if tmux eats it, `/voice tap` — which submits unreviewed) + alsa-utils on PATH as the `arecord` fallback (CLI and VS Code extension try their native audio-capture.node first; standalone `ldd` of the extension's copy says libasound.so.2 not found, but VS Code already maps libasound in-process — which path runs is unmeasured). Needs a claude.ai login (not API key), no SSH sessions. Seeded keys come back on every activation if deleted: turn off with the flag
    claudeCodeLanguage = ""; # Seed "language" into settings.json: dictation language AND Claude's reply language (one setting, docs 2026-12). "" = unset (dictation in English). e.g. "es", "pl". 2.1.329 prompt: "Use <lang> for all explanations, comments, and communications" — so a non-empty value also writes ~/.claude/rules/written-language.md (repo writing follows the repo's CLAUDE.md; English otherwise)
    claudeCodeTuiFullscreen = false; # Seed "tui": "fullscreen" into settings.json: Claude owns mouse selection and copies logical lines (tmux/terminal selection copies the wrap breaks)
    claudeCodeLocalBackendUrl = ""; # Root URL (no /v1) of an OpenAI-compatible llama-server; "" = off. Installs `<name>-ask` + `opencode-<name>` (claude-<name> retired 2026-10-16) (one-shot, stdin = context) — user/app/claude-code/local-backend.nix
    claudeCodeLocalBackendName = "nas"; # command suffix/prefix
    claudeCodeLocalBackendModel = ""; # fallback preset (an aiPresets chat preset) when nothing is loaded; "" = none (nas-ask / opencode-nas use the LOADED one)
    claudeProjectsWorkspaceEnable = false; # ~/Projects as ONE Claude workspace: router CLAUDE.md + shared allowlist + .mcp.json one level above the repos
    claudeProjectsWorkspaceDir = "Projects"; # Directory under $HOME that holds the project repositories
    claudeBrowserEnable = false; # brave-claude (AINF-646): own Brave profile driven over CDP by the `brave` MCP server (claude-mcp brave, playwright-mcp) next to Claude in Chrome; socket-activated on 127.0.0.1:claudeBrowserCdpPort, Brave on port+1. Needs a Sway session — user/app/claude-code/claude-browser.nix
    claudeBrowserWorkspace = null; # Sway workspace number its windows are assigned to (no_focus too); null = no rule
    claudeBrowserCdpPort = 9233; # socket-activated CDP endpoint the MCP server connects to; Brave itself listens on port + 1
    developmentToolsMinimalEnable = false; # VS Code + Claude Code + git-crypt only, without the full dev set (Aga's LAPTOP_A: she uses the Claude Code VS Code extension, not azure-cli or dbeaver)
    claudeCodeReadOnly = false; # When true, deny Edit/Write tools in Claude Code settings.json
    claudeBackupToNextcloudEnable = false; # Daily compressed backup of ~/.claude/ to Nextcloud folder
    # === Claude Code state sync across machines (DESK / LAPTOP_X13 / DESK_W11) ===
    bootLoaderTimeout = 2; # systemd-boot menu countdown (s); any key during it opens the menu, `systemctl reboot --boot-loader-menu=30` for a planned recovery. Measured 5.6 s loader time at 5 (2026-10-21)
    userManagerStopTimeout = "30s"; # DefaultTimeoutStopSec of the per-user systemd manager (default 90 s). Measured slowest user stop 2.05 s (2026-10-21)
    userManagerServiceStopTimeout = "120s"; # TimeoutStopSec of user@.service itself (upstream 120 s; it spends 2 phases on an unkillable process)
    claudeSyncEnable = false; # Client: ~/.claude memory+skills+plans via git, sessions via rsync, to the VPS hub; hooks + timer + `claude` wrapper (docs/akunito/infrastructure/services/claude-sync.md)
    claudeSyncHubUser = "akunito"; # Hub ssh user
    claudeSyncHubHost = "100.64.0.6"; # Hub Tailscale IP (VPS_PROD)
    claudeSyncHubPort = 56777; # Hub ssh port
    claudeSyncHubDir = "claude-sync"; # Hub directory under the hub user's home
    claudeSyncRetentionDays = 365; # cleanupPeriodDays on every client; the hub deletes one day earlier
    claudeSyncLeaseTtlSecs = 1200; # Hub: a session lease not renewed for this long is free (clients renew every 5 min while claude runs)
    claudeSyncSameHardware = [ [ "DESK" "DESK_W11" ] ]; # Hub: machines that can never run at once take each other's leases at once
    claudeSyncHubEnable = false; # Hub side (VPS_PROD): restricted forced-command shell, bare repo, retention + Telegram alerts
    claudeSyncHubKeys = [ ]; # Client public keys (one per machine, `claude-sync pubkey`), pinned to claude-sync-shell

    # === Documentation sites from private repos (VPS_PROD), published from git ===
    # One entry per site: { repo; webroot; interval?; deployKey?; cryptKey?; encryptedDirs?; }
    # A timer pulls, unlocks git-crypt, builds the Starlight site and swaps
    # <webroot>/current. See system/app/docs-sites.nix.
    docsSites = { };

    # === WSL (profile "wsl": NixOS-WSL inside Windows) ===
    wslWindowsUser = ""; # Windows account name; /mnt/c/Users/<this>/Nextcloud is bind-mounted at ~/Nextcloud so project paths match DESK
    gpgDisableScdaemon = false; # gpg-agent disable-scdaemon, for profiles with no smartcard/YubiKey (scdaemon's CCID driver scans USB) — AINF-550
    gpgPinentryCurses = false; # Terminal pinentry instead of pinentry-qt (headless / WSL)
    gpgCacheTtlSeconds = 28800; # gpg-agent default-cache-ttl(-ssh): seconds since last use before the passphrase is asked again
    gpgMaxCacheTtlSeconds = 86400; # gpg-agent max-cache-ttl(-ssh): hard cap; 34560000 (400 d) = once per agent lifetime
    gpgPinentryUseWallet = false; # Plasma only: PINENTRY_KDE_USE_WALLET=1 in gpg-agent's unit, so pinentry-qt offers "save" to KWallet and reads it back (Sway hosts already do, KDE sessions are excluded by pinentry itself) — AINF-619
    gpgPinentryWslg = false; # pinentry-qt as a WSLg window (DISPLAY=:0 pinned; curses fallback when WSLg is absent) — the prompt must never draw into a TTY Claude Code is rendering
    gpgPinentryWindowsNative = false; # NixOS-WSL only: the pinentry is a native Windows box through interop (WSLg wrapper as fallback). WSLg on DESK_W11 paints one window per boot (2026-10-02)
    sshAgentWindowsBridge = false; # SSH_AUTH_SOCK -> the Windows OpenSSH agent via npiperelay: DPAPI-sealed on disk, so it survives a PC restart (gpg-agent's cache is RAM-only = one prompt per WSL boot). Trade-off: no prompt at all, see system/security/ssh-agent-windows.nix
    nextcloudSyncFolder = ""; # Path to Nextcloud sync folder (e.g., "/home/user/Nextcloud")
    githubAccessToken = ""; # GitHub PAT to lift github.com anon rate limit on flake-input fetches (set from secrets/domains.nix in profiles; empty = anonymous, no secrets needed)
    jellyseerrApiKey = ""; # Jellyseerr API key for MCP server (set from secrets/domains.nix in profiles)
    jellyseerrUrl = "http://100.64.0.1:5055"; # Jellyseerr base URL for MCP server. Tailnet: NAS 5055 is tailscale0-only (per-interface firewall 2026-10-26), and 192.168.20.200 only ever answered hosts with a VLAN-20 leg (rp_filter)
    planeApiToken = ""; # Plane API token for MCP server (set from secrets/domains.nix in profiles)
    planeApiUrl = ""; # Plane instance URL (e.g., "https://plane.akunito.com")
    planeWorkspaceSlug = ""; # Plane workspace slug (e.g., "akuworkspace")
    grafanaTelegramBotToken = ""; # Telegram bot token for Grafana alert notifications (from @BotFather)
    grafanaTelegramChatId = ""; # Telegram chat ID for Grafana alert notifications
    # "Infra Alerts" is a forum group: each kind of message has its own topic (message_thread_id).
    # Empty = post to General. Values live in secrets/domains.nix (infraTelegram*ThreadId).
    infraTelegramDeploysThreadId = ""; # 🚀 Deploys — install.sh / autoSystemUpdate results
    infraTelegramAlertsThreadId = "";  # 🚨 Alerts — Alertmanager criticals + notify-failure
    infraTelegramWeeklyThreadId = "";  # 📋 Weekly — Sunday warning digest (infra-bot)

    grafanaMcpToken = ""; # Grafana service account token for MCP server (Viewer role)
    grafanaMcpUrl = ""; # Grafana instance URL (e.g., "https://grafana.akunito.com")
    dbClaudeReadonlyConnStr = ""; # PostgreSQL connection string for read-only MCP (e.g., "postgresql://claude_readonly:pass@host:5432/plane")
    n8nMcpApiKey = ""; # n8n API key for MCP server
    n8nMcpUrl = ""; # n8n instance URL (e.g., "https://n8n.akunito.com")
    babybuddyMcpToken = ""; # Baby Buddy API token of the person's non-superuser MCP account (claude-akunito; Aga's claude-aga lives in ~/.secrets/claude-mcp.env on her secrets-free laptops) (AINF-565, IRIN-39)
    babybuddyMcpUrl = ""; # Baby Buddy base URL for the MCP (tailnet vhost; /api/ is exempt from forward-auth)
    # Cloudflare Access origin check (system/app/cf-access-verify.nix, 2026-12-08): nginx auth_request validates the
    # Access JWT of every request to a nginxLocalServices.<name>.cfAccessPublic vhost. Off = no public Access origin at all.
    cfAccessVerifyEnable = false;
    cfAccessVerifyPort = 3020; # loopback; must be in firewallLoopbackNginxOnlyPorts (assertion)
    cfAccessVerifyTeam = ""; # <team> of <team>.cloudflareaccess.com (iss + JWKS URL)
    cfAccessVerifyAud = ""; # Application Audience (AUD) tag of the ONE Access application in front (secrets); empty = the verifier refuses to start
    cfAccessVerifyUsers = { }; # Access email (ASCII only, matched after ASCII lowercasing; non-ASCII refused) -> local user name sent as Remote-User (secrets)
    babybuddyLinkEnable = false; # "Login with Pocket ID" link service for our Baby Buddy Android build (AINF-572), system/app/babybuddy-link.nix
    babybuddyLinkAccounts = { }; # Pocket ID username -> Baby Buddy device account it may log in (e.g. { akunito = "akunito-pixel"; })
    babybuddyDigestEnable = false; # 08:00 Baby Buddy digest to the IRIN topic (AINF-578 phase 6, system/app/babybuddy-notify.nix); needs the image with evolution_digest
    babybuddyDigestTime = "08:00"; # Europe/Warsaw, HH:MM
    babybuddyFeedGapAlertEnable = false; # feed-gap alert every 10 min (threshold = feed_gap_h target); built, OFF until the parents set a threshold and decide
    postgresqlServerLocalAuthPrepend = ""; # pg_hba lines placed BEFORE `local all all peer` (that catch-all lets any OS user with a same-name role into every database)

    # Package module feature flags
    systemBasicToolsEnable = true; # Enable basic system tools (vim, wget, rsync, cryptsetup, etc.)
    systemNetworkToolsEnable = false; # Enable advanced networking tools (nmap, traceroute, dnsutils, etc.)
    ytDlpEnable = true; # yt-dlp on every NixOS machine (system/packages/yt-dlp.nix, imported by flake-base for all profiles)

    # === WiFi Security Audit ===
    wifiAuditEnable = false; # Enable WiFi security audit toolkit (aircrack-ng, hcxtools, hashcat, wireshark, etc.) — for AUTHORIZED testing of own networks only

    # Homelab feature flags
    cloudflaredEnable = false; # Enable Cloudflare tunnel service (remotely-managed, token at /etc/secrets/cloudflared-token)
    acmeEnable = false; # Enable ACME (Let's Encrypt) certificate management
    acmeCopyToSharedCerts = true; # Copy certs to /mnt/shared-certs (Proxmox shared mount; disable on VPS)
    acmeEmail = "admin@example.com"; # Email for Let's Encrypt notifications
    grafanaEnable = false; # Enable Grafana/Prometheus monitoring stack (only on monitoring server)
    grafanaLocalSslEnable = true; # Enable local SSL vhosts (requires /mnt/shared-certs/ from Proxmox)
    grafanaOauthAdminGroup = ""; # AINF-603: Pocket ID group whose members get org Admin on OAuth login; "" = every OAuth login is Viewer
    prometheusBasicAuthHtpasswd = null; # htpasswd content for Prometheus nginx auth (null = no auth)
    prometheusRetentionSize = null; # null = time-only retention (90d); e.g. "20GB" adds --storage.tsdb.retention.size (oldest blocks dropped first)
    financeUser = ""; # Finance Tagger Flask app login username (set from secrets/domains.nix)
    financePassword = ""; # Finance Tagger Flask app login password (set from secrets/domains.nix)

    # === Nginx Local Access (*.local.akunito.com via Tailscale) ===
    nginxLocalEnable = false; # Enable Tailscale-only nginx vhosts for local service access
    nginxLocalListenAddress = "127.0.0.1"; # IP to bind local nginx vhosts (set to Tailscale IP on VPS)
    nginxLocalServices = {}; # Attrset of services: { grafana = { port = 3002; }; status = { port = 3009; }; }
    nginxLocalTinyauth = { enable = false; }; # Pocket ID forward-auth for nginxLocalServices with forwardAuthGroups (system/app/nginx-local.nix, AINF-518)

    # === Gitea (private git, Tailscale-only) ===
    # AINF-505: pin Gitea's SSH host keys fleet-wide (system/security/gitea-client.nix) so the deploy chain's
    # BatchMode fetch from origin = Gitea never fails on an unknown host key. Profiles enable it; the VPS too.
    giteaClientEnable = false;
    giteaClientHost = "gitea.local.akunito.com";
    giteaClientPort = 2223;
    giteaClientHostAliases = [ "100.64.0.6" "127.0.0.1" "172.26.5.155" ]; # tailnet, loopback (VPS itself), WireGuard
    giteaEnable = false; # Enable Gitea NixOS native service (system/app/gitea.nix)
    giteaDomain = ""; # e.g. "gitea.local.akunito.com" (served by nginx-local)
    giteaPort = 3012; # HTTP, 127.0.0.1 only
    giteaSshPort = 2223; # built-in SSH server; never in the public firewall (2222 was the public initrd SSH until 2026-10-25)
    giteaMailFrom = ""; # "" = mailer off
    giteaPackagePin = false; # gitea package (not the module) from the fixed flake input nixpkgs-gitea (1.27.3); lift = AINF-638, docs/akunito/plans/gitea-28-migration.md
    giteaStateDir = "/var/lib/gitea"; # AINF-638: a major upgrade migrates a COPY into a new dir (VPS_PROD: /var/lib/gitea28); non-default dirs need <dir>/.migration-ready to start
    giteaDbName = "gitea"; # AINF-638: DB of that state dir (VPS_PROD: gitea28); createDatabase only for "gitea"
    giteaMirrorEnable = true; # false = [mirror] ENABLED=false (no push/pull mirror sync) for a first start after a migration
    giteaRehearsalEnable = false; # AINF-638: throwaway NixOS container "gitea28" (system/app/gitea-rehearsal.nix) — Gitea 28 on a COPY, own PostgreSQL, no egress
    giteaRehearsalPhase = "upgrade"; # "upgrade" (nixpkgs-stable 28.x on /var/lib/gitea28 + DB gitea28) | "rollback" (nixpkgs-gitea 1.27.3 on /var/lib/gitea + DB gitea)

    # === Vaultwarden (password manager) ===
    vaultwardenEnable = false; # Enable Vaultwarden NixOS native service
    vaultwardenDomain = ""; # Public domain (e.g., "vault.akunito.com")
    vaultwardenPort = 8222; # Internal port (localhost only)
    vaultwardenDrPushEnable = false; # AINF-511, VPS: hourly age-encrypted copy to the NAS standby (vaultwarden-dr-push.nix)
    vaultwardenDrRecipient = ""; # age public key printed by `vault-dr-keygen` on the NAS; empty = nothing is pushed
    vaultwardenDrTarget = "akunito@100.64.0.1"; # ssh destination (key restricted to rrsync -wo there)
    nasVpsBackupKeys = [ ]; # NAS (vps-ssh-gate.nix): VPS key(s) for restic sftp + rsync pulls, sandboxed; each starts with from="<tailnet IP>"
    nasVpsBackupReadPaths = [ ]; # read-only inside that sandbox
    nasVpsBackupWritePaths = [ ]; # writable inside it (restic repos, pfSense config copies)
    nasVpsBotKeys = [ ]; # VPS key(s) of the Telegram/Discord bots, limited to their own commands
    nasVpsBotContainers = [ ]; # containers those bots may inspect and rcon
    vaultwardenStandbyEnable = false; # AINF-511, NAS: dormant standby, vault-dr-up/down (vaultwarden-standby.nix)
    vaultwardenStandbyPushKeys = [ ]; # VPS push key(s): /var/lib/vaultwarden-dr-push/id_ed25519.pub, prefixed with from="<tailnet IP>"
    vaultwardenStandbyLan = "192.168.8.0/24"; # 443 is opened to this range while the standby runs
    vaultwardenStandbyLanIp = ""; # address the pfSense host override points at (printed by vault-dr-up)
    vaultwardenStandbyProbeHost = ""; # name the clients use; vault-dr-up refuses while the VPS answers on it
    vaultwardenStandbyProbeIp = ""; # VPS tailnet IP
    vaultwardenSmtpFrom = ""; # Envelope sender; empty = "vault@<vaultwardenDomain>".
    # Set this to an address on the APEX domain: SMTP2GO verifies domains, and
    # relying on it accepting a subdomain sender is a thinner guarantee.

    gpuMonitoringEnable = true; # Enable GPU monitoring (btop-rocm, nvtop, radeontop)

    # === Control Panel (Web-based infrastructure management) ===
    dotfilesPath = "/home/akunito/.dotfiles"; # Path to dotfiles repository

    # === Prometheus Exporters (for monitored nodes) ===
    prometheusWorkstationExporterEnable = false; # Lightweight node exporter for workstations (textfile + filesystem + diskstats only)
    prometheusExporterEnable = false; # Enable Node Exporter on this host
    prometheusExporterCadvisorEnable = false; # Enable cAdvisor for Docker metrics on this host
    prometheusExporterLocalOnly = false; # Bind exporters to 127.0.0.1 (true on VPS, false on remote nodes)
    prometheusHostHealthEnable = false; # Textfile metrics node_exporter can't see: docker rootful/rootless daemon up, failed system+user units (VPS, NAS)

    # === Infra Alerts Telegram (AINF-368) ===
    infraNotifyEnable = false; # Install `infra-notify`: install.sh/autoSystemUpdate announce deploy results + post-deploy check
    infraNodeName = ""; # Prometheus node label of this machine (nas, vps, desk, x13, laptop_a, desk_a); "" = hostname
    infraBotUrl = ""; # Bot relay base URL on the VPS Tailscale IP (e.g. "http://100.64.0.6:8765"); the only transport for secrets-free nodes
    infraBotEnable = false; # Run the infra-bot daemon (relay + /status commands) — monitoring server only
    infraBotPort = 8765; # Relay listen port on the tailscale0 interface
    infraRestartEnable = false; # Install `infra-restart` + sudoers so the bot can restart docker-rootless/rootful here (VPS, NAS)
    infraRestartSshTargets = {}; # Bot only: node -> "user@host" for remote /restart over BatchMode ssh (e.g. { nas = "akunito@100.64.0.1"; })
    # Bot only: /svc list|start|stop for the on-demand stacks of one node, through its `nas-svc` over BatchMode ssh
    infraOnDemandSshTarget = "";   # "user@host"; empty disables /svc
    infraOnDemandNode = "nas";     # Prometheus node label of that host
    infraAiHost = "";              # NAS tailnet IP serving ai-presets :8093 + gate :8090; empty disables /ai
    infraOnDemandServices = [ ];   # names as `nas-svc list` prints them (that node's nasOnDemandDockerProjects basenames)
    infraOnDemandContainers = [ ]; # their container names, hidden from the "stopped" count in /status
    infraOnDemandAliases = { };    # extra name -> service, accepted by /start and /stop (e.g. { emulators = "romm"; })
    infraOnDemandLinks = { };      # service -> URL shown once /start has it healthy
    infraOnDemandStopConfirm = [ ]; # services whose /stop still asks to confirm (someone may be using them)
    healthchecksPingUrl = ""; # healthchecks.io ping URL (dead-man's switch); "" = no ping timer
    prometheusNodeExporterPort = 9100; # Port for Node Exporter
    prometheusCadvisorPort = 9092; # Port for cAdvisor
    # Remote targets for Prometheus scraping (used by monitoring server only)
    # role: "always_on" nodes get HostDown alerts (and the NAS a sleep mute);
    # "roaming" (default) nodes are laptops/desktops that are off most of the day —
    # only disk/RAM/failed-unit/stale-update rules apply while they are up.
    prometheusRemoteTargets = [
      # Example:
      # { name = "lxc_home"; host = "192.168.8.80"; nodePort = 9100; cadvisorPort = 9092; role = "always_on"; }
    ];
    # Per target, optional: scrapeInterval/scrapeTimeout ("60s"/"5s"); onlineGate = true scrapes it through
    # file_sd only while `tailscale status` shows its host online (needs this flag; AINF-463).
    prometheusOnlineGateEnable = false;

    # === Blackbox Exporter (for HTTP/HTTPS and ICMP probes) ===
    prometheusBlackboxEnable = false;
    prometheusBlackboxHttpTargets = [];   # [{name, url, module}]
    prometheusBlackboxIcmpTargets = [];   # [{name, host}]

    # === PVE Exporter (Proxmox metrics) ===
    prometheusPveExporterEnable = false;
    prometheusPveHost = "";
    prometheusPveUser = "prometheus@pve";
    prometheusPveTokenName = "prometheus";
    prometheusPveTokenFile = "";  # Path to file containing API token

    # === PVE Backup Monitoring (queries Proxmox API for backup status) ===
    prometheusPveBackupEnable = false;

    # === pfSense Backup Monitoring (SSH pull from pfSense + rsync to NAS) ===
    prometheusPfsenseBackupEnable = false;
    prometheusPfsensePfStatsEnable = false; # pfctl -si over one long-lived SSH session → pfsense_pf_* textfile (NET-SNMP has no PF MIB)
    prometheusPfsenseBackupLocalDir = "/var/lib/pfsense-backups"; # Local backup dir on VPS
    prometheusPfsenseBackupNasDir = "/mnt/ssdpool/pfsense-backups"; # Rsync target on NAS
    prometheusPfsenseBackupKeepDays = 30; # Retention in days

    # === SNMP Exporter (pfSense/network devices) ===
    prometheusSnmpExporterEnable = false;
    prometheusSnmpCommunity = "";  # SNMP community string
    prometheusSnmpTargets = [];    # [{name, host, module}]

    # === Graphite Exporter (kept as dormant scaffolding; TrueNAS-era producer removed) ===
    prometheusGraphiteEnable = false;
    prometheusGraphitePort = 9109;       # Prometheus scrape port
    prometheusGraphiteInputPort = 2003;  # Graphite input port

    # === NAS Backup Monitoring (checks restic snapshot timestamps via SSH) ===
    prometheusNasBackupEnable = false;
    prometheusNasBackupHost = "192.168.20.200"; # NAS storage IP
    prometheusNasBackupUser = "akunito";        # SSH user for snapshot queries

    # === NAS Offsite Backup (VPS pulls Docker data + configs from NAS) ===
    # On-disk paths preserve their TrueNAS-era names ("/var/lib/truenas-backups",
    # "/etc/secrets/truenas-api-key") to avoid restic repo / secret migration —
    # backup history survives the rename.
    nasResticBackupEnable = false;
    nasResticBackupHost = "192.168.20.200";                          # NAS storage IP
    nasResticBackupUser = "akunito";                                 # SSH user for rsync
    # nasResticBackupApiKeyFile + nasResticBackupApiPort removed — TrueNAS UI
    # on 9443 isn't served by the NixOS NAS; the config-export block they
    # backed was retired in restic-backup-nas.nix.
    nasResticBackupLocalDir = "/var/lib/truenas-backups";             # Local staging + restic repo dir (path kept — live restic repos)

    # === NAS services module (system/app/nas-services.nix) ===
    nasServicesEnable = false;
    nasLanInterfaceMac = ""; # LAN fallback leg matched by permanent MAC ("" = by nasLanInterface name)
    nasAhciMaskPortMap = null; # "<pci addr>=<hex mask>" -> ahci.mask_port_map kernel param: hide unwired AHCI ports (no link resume on S3)
    nasZfsImportSkipUdevSettle = false; # zfs-import-<extraPool> drop Wants/After systemd-udev-settle; poolReady's 60 x 1 s ONLINE loop does the waiting
    # Compose projects under /mnt/ssdpool/docker/compose started at boot, stopped
    # before suspend and started again after resume.
    nasRootDockerProjects = [ ];
    nasRootlessDockerProjects = [ "npm" "cloudflared" "media" "monitoring" ];
    # Rootless projects that exist but are NEVER started by the system: `nas-svc`
    # starts them, the pre-suspend hook takes down whichever is running, nothing
    # brings them back. Paths relative to the compose dir; the basename is the name.
    nasOnDemandDockerProjects = [ ];
    # Basenames of on-demand stacks whose images `nas-svc` tags nas-ondemand/* so the reaper keeps them.
    nasOnDemandImageKeepProjects = [ ];
    # Before suspend, take down every running container in neither list above (nas-docker-sweep);
    # nothing brings them back. Excluded names have a lifecycle of their own.
    nasUnlistedSweepEnable = false;
    nasSweepExcludeContainers = [ ];

    # === Centralized Database Server (LXC_database) ===
    # Database bind address: "0.0.0.0" for LAN access (LXC), "127.0.0.1" for local-only (VPS)
    databaseBindAddress = "0.0.0.0";
    # Explicit listen list for PostgreSQL / MariaDB / Redis / PgBouncer; [ ] = databaseBindAddress.
    # Each module joins it in its own syntax (postgres "a,b", redis "a b", mariadb "a,b", pgbouncer "a,b").
    databaseListenAddresses = [ ];
    # net.ipv4.ip_nonlocal_bind: lets a service bind an address whose interface is not up yet
    # (tailscale0 appears ~5 s after boot, after the databases start). Cost: a mistyped address
    # binds silently, and any host process may bind a foreign IPv4 (spoofed UDP/SYN source);
    # containers keep 0 in their own netns.
    ipNonlocalBind = false;
    # Open database ports in firewall (true for LXC/LAN access, false for VPS where only local access needed)
    databaseFirewallOpen = true;

    # PostgreSQL server configuration
    postgresqlServerEnable = false;
    postgresqlServerPort = 5432;
    postgresqlServerPackage = null; # Set to specific package version (e.g., pkgs.postgresql_17)
    postgresqlServerDatabases = []; # List of database names to create
    postgresqlServerUsers = []; # List of { name, passwordFile, ensureDBOwnership } records
    postgresqlServerAuthentication = ""; # Extra pg_hba.conf entries
    # CIDRs given `host all all <cidr> scram-sha-256` in pg_hba (LAN, WireGuard tunnel, tailnet). Changing it restarts postgresql (hba_file lives in the store config).
    postgresqlServerNetworkClients = [ "192.168.8.0/24" "172.26.5.0/24" "100.64.0.0/10" ];

    # MariaDB server configuration
    mariadbServerEnable = false;
    mariadbServerPort = 3306;
    mariadbServerDatabases = []; # List of database names to create
    mariadbServerUsers = []; # List of { name, passwordFile, privileges } records

    # PgBouncer connection pooler
    pgBouncerEnable = false;
    pgBouncerPort = 6432;
    pgBouncerPoolMode = "transaction";
    pgBouncerMaxClientConn = 1000;
    pgBouncerDefaultPoolSize = 20;

    # Redis server configuration
    redisServerEnable = false;
    redisServerPort = 6379;
    redisServerMaxMemory = "1gb";
    redisServerPasswordFile = ""; # Path to file containing Redis password

    # Database backup configuration
    postgresqlBackupEnable = false;
    mariadbBackupEnable = false;
    databaseBackupLocation = "/var/backup/databases";
    databaseBackupStartAt = "*-*-* 02:00:00"; # Daily at 2 AM
    databaseBackupRetainDays = 7;

    # Hourly backup configuration (in addition to daily)
    databaseBackupHourlyEnable = false; # Enable hourly backups (custom format only, 3-day retention)
    databaseBackupHourlySchedule = "*:00:00"; # Every hour at :00
    databaseBackupHourlyRetainCount = 72; # Keep 72 most recent (3 days of hourly backups)
    databaseBackupHourlyExcludeTableData = { }; # { db = [ "table" ]; }: schema only in the hourly dump, daily stays full

    # Redis BGSAVE before backups (ensures Redis data consistency)
    redisBgsaveBeforeBackup = false; # Trigger Redis BGSAVE before database backups
    redisBgsaveTimeout = 60; # Seconds to wait for BGSAVE completion

    # Database monitoring exporters
    prometheusPostgresExporterEnable = false;
    prometheusPostgresExporterPort = 9187;
    prometheusMariadbExporterEnable = false;
    prometheusMariadbExporterPort = 9104;
    prometheusRedisExporterEnable = false;
    prometheusRedisExporterPort = 9121;

    # === Local Nix binary cache ===
    # Server half (one machine, normally DESK) — see system/app/nix-binary-cache.nix
    nixBinaryCacheServeEnable = false;
    nixBinaryCachePort = 5000;
    nixBinaryCacheBindAddress = "[::]";        # firewall decides who reaches it
    nixBinaryCacheOpenFirewallTailscale = true;
    nixBinaryCacheLanInterfaces = [ ];         # e.g. [ "bond0" ] for full LAN speed
    nixBinaryCachePriority = 30;               # < 40 so it beats cache.nixos.org
    # Client half — see system/app/nix-binary-cache-client.nix
    #
    # Left EMPTY by default on purpose: a machine that cannot reach DESK would
    # burn the full connect-timeout on every narinfo query. Opt in per profile
    # (the akunito machines set nixBinaryCacheSubstituters = [ deskCache ]).
    nixBinaryCacheSubstituters = [ ];
    nixBinaryCachePublicKeys = [ ];
    # AINF-505 phase 1: build farm on VPS_PROD (system/app/nix-build-farm.nix) — builds every listed
    # profile's toplevel at each new dotfiles head and roots it for harmonia. Build-only; no lock commit yet.
    # Hourly sweep of decrypted dotfiles copies (*-source) out of /nix/store + keep-derivations=false
    # (system/security/store-source-sweep.nix). Mandatory on hosts that serve their store (harmonia).
    nixStoreSourceSweepEnable = false;
    claudeMcpEnvFromSecrets = false; # AINF-504: MCP creds from /etc/secrets/claude-mcp.env instead of HM store files (needs system/app/claude-mcp-env.nix)
    # nix-daemon trusts the admin users: @wheel on work/personal profiles, the primary user on WSL. Trusted = root through
    # the daemon (any substituter, unsigned imports, --option sandbox false / post-build-hook / builders). false = NixOS's
    # own [ "root" ] only. Untrusted users keep every flow we use except a user-run build with nixRemoteBuildEnable's
    # NIX_CONFIG (the daemon drops `builders` but honours max-jobs = 0): sync-user.sh gets no builder config and install.sh
    # reverts it before Home Manager when the caller is untrusted (remote-build-preflight.sh --user-trusted); the root
    # nixos-rebuild stays remote. Per-flow test: scripts/tests/nix-untrusted-user-test.sh (--pre-check before deploy).
    nixTrustAdminUsers = true;
    # Remote builds on the VPS for dev machines (system/app/nix-remote-build.nix + nix-build-serve.nix)
    nixRemoteBuildEnable = false;    # client: install.sh/sync-user.sh send this run's builds to the VPS
    nixRemoteBuildHost = "100.64.0.6";
    nixRemoteBuildPort = 56777;
    nixRemoteBuildMaxJobs = 2;
    nixRemoteBuildHostKey = "";      # VPS ssh host key (public)
    nixRemoteBuildFeatures = [ "big-parallel" "benchmark" ]; # VPS supportedFeatures: no kvm/nixos-test, it has no /dev/kvm (2026-12-14)
    # AINF-663: more builders, opt-in per run only (/etc/nix/machines-extra; install.sh keeps the VPS alone). Entries:
    # { name; host; port ? 22; hostKey; maxJobs ? 1; speedFactor ? 1; features ? [ ]; compression ? false; }
    nixRemoteBuildExtraMachines = [ ];
    nixBuildServeEnable = false;     # server: nix-ssh ssh-ng store for the clients below
    nixBuildServeKeys = [ ];         # client root keys, each with from="<tailnet IP>"
    nixDaemonCpuQuota = null;        # e.g. "600%": shared cap for farm + remote builds
    nixBuildServeMemoryHigh = "12G"; # with nixDaemonCpuQuota, unless nixDaemonBackgroundEnable (then its % caps apply)
    nixBuildServeMemoryMax = "16G";
    nixDaemonBackgroundEnable = false; # AINF-527: nix-daemon CPUWeight 10 + IO idle + MemoryHigh (system/hardware/performance.nix)
    nixDaemonMemoryHigh = "45%";      # AINF-527: nix-daemon throttle point (% of physical RAM)
    nixDaemonMemoryMax = "65%";       # backstop; OOMPolicy=continue kills only the build
    nixDaemonCpuIdle = false;         # with nixDaemonBackgroundEnable: nix-daemon SCHED_IDLE instead of batch (system/hardware/performance.nix)
    nixBuildReserveMin = 4;           # threads always left to the desktop by local builds (AINF-527)
    nixBuildReservePercent = 25;      # …or this % of nproc if larger; the rest = build budget, split jobs x cores at boot
    nixBuildMaxCoresPerJob = 4;
    wireguardServerEgressFilter = false; # AINF-500: only replies / tailscale 41641 / gw ping leave on wg0
    headscaleNodeAdminEnable = false;  # AINF-496: system/app/headscale-node-admin.nix (/lost in infra-bot, guest expiry)
    headscaleNodeAdminProtected = [ "vps-prod" ];  # nodes the wrapper refuses to expire/delete
    sshKnownSources = [ ];  # AINF-498: ssh login sources that are expected; others → SshdLoginUnknownSource (critical)
    sshUnknownKeyAlertEnable = false; # AINF-622: host-health exports logins whose (user, key fingerprint) is not in this host's NixOS-declared keys → SshdLoginUnknownKey (critical); needs prometheusHostHealthEnable
    journalUploadEnable = false;     # AINF-498: push the journal to journalUploadUrl (system/app/journal-offhost.nix)
    journalUploadUrl = "";
    journalRemoteEnable = false;     # AINF-498: receive other hosts' journals (systemd-journal-remote)
    journalRemotePort = 19532;
    # AINF-505 phase 3: the node deploys origin/main by itself once the farm has built it (system/security/auto-deploy.nix,
    # scripts/autoSystemDeploy.sh). Never -u. Servers: Friday after the farm's weekly commit; laptops: retry while on AC.
    autoSystemDeployEnable = false;
    autoSystemDeployUser = "akunito"; # owner of ~/.dotfiles on the node
    autoSystemDeployOnCalendar = "Fri *-*-* 15:00:00";
    autoSystemDeployInstallFlags = ""; # "-d" on docker hosts (containers are left alone)
    autoSystemDeployRequireFarm = true; # skip (exit 75) unless farm.local says the rev is built ok for this profile
    autoSystemDeployRetryEvery = null; # laptops: e.g. "3h" (OnUnitInactiveSec + resume kick + AC condition)
    autoSystemDeployMinAgeDays = 6; # laptop mode: same flake.lock → deploy only if the last deploy is older than this
    autoSystemDeployFarmProfile = null; # farm status to trust when the farm does not build this profile (LAPTOP_YOGA → "LAPTOP_A")
    # AINF-637 staged lock rollout (docs/akunito/plans/lock-rollout.md §3.3): gate on the farm's rollout record.
    autoSystemDeployLockGate = "off"; # off | log (decision logged, nothing held) | enforce (hold = exit 75 + one Telegram line per lock; `dotfiles-deploy-now --accept-lock SHA` overrides)
    autoSystemDeployLockAfter = [ ]; # rings that must be confirmed/n/a for main's lock first (VPS: [ "NAS_PROD" ])
    autoSystemDeployLockMinAgeHours = 0; # scheduled runs: main's lock must be at least this old (DESK_A 26, laptops 44)
    autoSystemDeployRecheckAfterHours = null; # second pass (autoSystemDeploy-recheck.timer, hourly): suite again this many hours after "deployed" → confirmed/suspect (NAS, VPS 4); null = off
    autoSystemDeployRecheckWindow = null; # "HH:MM-HH:MM" (same day) the second pass may run in (NAS "16:30-22:30": asleep 23:00-16:00); null = any time
    # AINF-637 phase 5 (plan §5): reboot required → one Plane ticket with a due date + one Telegram line
    rebootNoticeEnable = false; # node: host-health publishes nixos_reboot_state (booted vs profile kernel/modules/params, rootless dockerd, blocked lock) + autoSystemDeploy's deploy note (needs prometheusHostHealthEnable)
    rebootTicketEnable = false; # reconciler (system/app/reboot-ticket.nix, every 30 min): reads Prometheus, opens/updates/closes the tickets of rebootTicketProfiles
    rebootTicketProfiles = [ ]; # profiles whose nixos_reboot_state the reconciler handles
    rebootTicketHoldHours = 1; # the need must hold this long on the node before a ticket opens (a rolled-back deploy flips it for minutes)
    rebootTicketDueDays = 7; # target_date = today + this
    rebootTicketChecklists = { }; # { PROFILE = "<html>"; } appended to that node's ticket body
    # Waybar indicator (left of the coffee/idle button) when the farm has built a newer dotfiles lock for this
    # profile than the one deployed here; click = dotfiles-sync + install.sh (user/wm/sway/scripts/waybar-dotfiles-update.sh).
    waybarDotfilesUpdateEnable = false;
    lockRolloutEnable = false; # AINF-637 plan §4: `lock-rollout` CLI (scripts/lock-rollout, system/app/lock-rollout.nix): forced flake.lock rollout DESK → NAS_PROD → VPS_PROD; DESK only (the first ring)
    nixBuildFarmEnable = false;
    nixBuildFarmProfiles = [ ]; # e.g. [ "VPS_PROD" "NAS_PROD" "DESK" "LAPTOP_X13" ]
    nixBuildFarmRepo = "ssh://git@gitea.local.akunito.com:2223/akunito/my_nixos.git";
    nixBuildFarmBranch = "main";
    nixBuildFarmPollSeconds = 60; # between polls (OnUnitInactiveSec)
    nixBuildFarmCores = 4; # --cores per build and CPUQuota of the evaluator
    nixBuildFarmMaxJobs = 1;
    nixBuildFarmKeepRevs = 3; # gcroots kept per profile (≈ weeks of locks)
    nixBuildFarmMinFreeGB = 50; # do not build below this free space in /nix/store
    nixBuildFarmMemoryMax = "12G";
    # Phase 2 (weekly lock bump by the bot). Inputs that follow a branch and may move inside the channel;
    # never the channel name itself (nixos-YY.MM in flake.nix is a human change) nor the rev-pinned inputs.
    nixBuildFarmUpdateInputs = [ "nixpkgs" "nixpkgs-stable" "home-manager-stable" "home-manager-unstable" "stylix" "nixos-hardware" "rust-overlay" "nixvim" "blocklist-hosts" ];
    nixBuildFarmWeeklyEnable = false; # timer for the weekly candidate build (observation mode without Commit)
    nixBuildFarmWeeklyCalendar = "Fri *-*-* 13:00:00";
    nixBuildFarmCommit = false; # true = the bot commits flake.lock to main when every profile builds green
    nixBuildFarmRolloutRings = [ ]; # AINF-637: profiles tracked in the rollout record (nix-farm-rollout timer; empty = off)
    nixBuildFarmRolloutGateRings = [ ]; # the rings some node's autoSystemDeployLockAfter names: only they decide "done" (empty = all)
    nixBuildFarmRolloutInstances = { }; # AINF-706: ring profile -> Prometheus instance of its own node_exporter; a phase counts only from there
    nixBuildFarmRevert = false; # AINF-637 phase 7: a failed ring of the bot's weekly lock → the farm commits the previous lock back to main (once; never a human's lock)
    nixBuildFarmRolloutAlerts = false; # AINF-637 phase 7: Telegram when a rollout record is done and when it is still rolling after 48 h
    nixBuildFarmGitCryptKeySource = "/home/akunito/.git-crypt/dotfiles-key"; # copied once (root) for the farm user
    nixBinaryCacheConnectTimeout = 5;          # seconds; keeps a sleeping cache from stalling builds
    nixBinaryCacheNegativeTtl = 60;            # remember a genuine miss briefly, but re-check once DESK is back
    nixExtraCachesEnable = false;              # pwndbg + nix-community Cachix for flake inputs (system/app/nix-extra-caches.nix)

    # === Nix build parallelism ===
    # null = leave Nix's own default (max-jobs = auto, cores = 0 = all threads).
    # That default means "cores" parallel derivations, each free to use every
    # thread — on an 8-core laptop a Home Manager update hits load ~17 and the
    # machine is unusable. Cap it per profile on machines someone is sitting at.
    #   nixMaxJobs   = derivations built concurrently
    #   nixBuildCores = threads per derivation (0 = all)
    # Peak thread count is roughly nixMaxJobs * nixBuildCores.
    nixMaxJobs = null;
    nixBuildCores = null;

    # === Resource guards (system/hardware/resource-limits.nix) ===
    # false = nothing applied. true = DefaultOOMPolicy=continue (an OOM kill no longer
    # stops the unit -- on WSL that unit was init.scope, i.e. the distro) + cgroup caps on
    # user-<uid>.slice (shell work: builds, tests, Claude) and on nix-daemon (deploys).
    # Sized per profile against the memory the machine really has for them; nixMaxJobs /
    # nixBuildCores above cap the parallelism of the deploy half.
    resourceLimitsEnable = false;
    limitsUserMemoryHigh = "10G";   # throttle (reclaim) above this
    limitsUserMemoryMax = "12G";    # kill the largest process in the slice above this
    limitsUserCpuQuota = "600%";    # 6 CPUs worth, leaves the rest to services and the host
    limitsNixMemoryHigh = "8G";
    limitsNixMemoryMax = "10G";
    limitsNixCpuQuota = "600%";

    # === Nix store housekeeping (workstation profiles) ===
    nixGcAutomatic = true;
    nixGcDates = "weekly";
    nixGcOptions = "--delete-older-than 30d";

    # === Btrfs scrub ===
    # Detects (cannot repair, on single-device volumes) silent corruption.
    btrfsAutoScrubEnable = false;
    btrfsAutoScrubInterval = "monthly";
    btrfsAutoScrubFileSystems = [ "/" ];
    zramSwapEnable = false; # zram swap (prio 100) ahead of disk swap + zram sysctls - system/hardware/zram.nix (AINF-443)
    zswapEnable = false; # zswap (zstd, 25 %, shrinker) in front of the disk swap, swappiness 100; excludes zram - system/hardware/zswap.nix (AINF-548)
    maintenanceResumeGuardEnable = false; # nix-gc/optimise/docker reapers/claude backup wait 8-18 min after resume/boot + low io PSI; gc at idle class; optimise monthly - system/hardware/maintenance-resume-guard.nix (AINF-548)

    # === Docker firewall backstop ===
    # Published container ports bypass networking.firewall (they traverse
    # FORWARD, not INPUT). When enabled, unsolicited inbound traffic to
    # containers is dropped on the listed interfaces via the DOCKER-USER chain.
    # See system/security/docker-firewall.nix.
    dockerFirewallEnable = false;
    dockerFirewallExternalInterfaces = [ ]; # e.g. [ "bond0" "eno1" "tailscale0" ]
    # Exceptions, evaluated before the drops:
    #   [ { interface = "tailscale0"; port = 3110; protocol = "tcp"; } ]
    dockerFirewallAllowedPorts = [ ];

    # === Rootless Docker tuning (AINF-407) ===
    # Containers reach the host's 127.0.0.1 via 10.0.2.2 (VPS/NAS rely on it for
    # host databases/Postfix). Workstations set false: there it would expose
    # llama-server and dev databases to every container.
    dockerRootlessHostLoopback = true;
    # Register the `krun` runtime (crun + libkrun: one KVM microVM per container)
    # on the rootless daemon. Opt-in per container with `--runtime krun`.
    dockerRootlessKrunEnable = false;
    # AINF-557: the rootless docker.service (wantedBy the lingering user manager's default.target) waits up to this
    # many seconds for an IPv4 on tailscale0 before dockerd starts. Measured on DESK 2026-11-16: dockerd came up 2 s
    # after tailscaled but before tailscale0 had 100.64.0.5, and a container publishing on that IP started with no
    # listener and no error; only a daemon restart rebinds it. On timeout it logs and starts anyway. 0 = no wait.
    # Workstations module only (system/app/docker-rootless-workstation.nix); needs tailscaleEnable.
    dockerRootlessWaitTailnetSeconds = 0;
    # Weekly reaper (lib/docker-image-reap.nix, rootless docker-prune unit; AINF-474).
    dockerImageReapCacheDays = 7;         # build cache unused this many days goes; 0 = all dangling cache, no age filter
    dockerImageReapCacheMax = null;       # e.g. "5GB": then `builder prune --max-used-space` bounds what is left
    dockerImageReapAnonVolumeDays = null; # e.g. 30: also remove DANGLING ANONYMOUS volumes (64-hex name, no compose label) older than N days. null = never touch volumes (NAS)

    # === REA sandbox (AINF-408) ===
    # rea-case/rea-cli/rea-claude + the Nix-built image (Ghidra 12.1.4 & tools) and
    # the noexec ~/rea/cases mount. Needs dockerRootlessEnable + dockerRootlessKrunEnable.
    reaSandboxEnable = false;

    # === Database Client Credentials (for workstations) ===
    # Generate ~/.pgpass and ~/.my.cnf for CLI tools and DBeaver
    dbCredentialsEnable = false;
    # Database server host (VPS via Tailscale)
    dbCredentialsHost = "vps-prod";  # VPS Tailscale hostname (was 100.64.0.6)
    # PostgreSQL credentials (plane, liftcraft databases)
    # List of { database, user, passwordSecret } where passwordSecret is the
    # ATTRIBUTE NAME in secrets/domains.nix — never the password value itself.
    # Passing the value (legacy `password = secrets.X`) bakes it into a
    # world-readable /nix/store path; see user/app/database/db-credentials.nix.
    dbCredentialsPostgres = [];
    # MariaDB credentials (nextcloud database) — same { database, user, passwordSecret } shape
    dbCredentialsMariadb = [];
    # Redis credentials — attribute NAME in secrets/domains.nix (preferred)
    dbCredentialsRedisPasswordSecret = "";
    # Legacy literal form; leaks into the store. Kept only for unmigrated profiles.
    dbCredentialsRedisPassword = "";

    # Sway/SwayFX monitor inventory (data-only; safe default for all profiles)
    # Profiles can override/populate this and then build `swayKanshiSettings` from it.
    swayMonitorInventory = { };

    # Deterministic workspace->output pinning by hardware ID (anti-drift).
    # List of { criteria = "<make model serial>"; group = N; }: group N owns
    # workspaces N1..N0 (group 1 => 11-20). Emits declarative
    # `workspace N output` lines in swayfx-config.nix and feeds the hotplug
    # restore script's orphan migration.
    swayWorkspaceOutputPins = [ ];

    # NOTE (2026-09-07): the monitor-hotplug snapshot/restore daemon and the
    # headless "parking" of switched-off monitors were REMOVED by decision:
    # sway's native behaviour is kept (pins above bring workspaces back to
    # their monitor; sticky floating windows stay where sway evacuated them).
    # A DP monitor switched OFF is indistinguishable from an unplugged cable
    # at the kernel level; the only way to make "nothing happen" is forcing
    # the connector (video=DP-1:e + drm.edid_firmware), not done.

    # Sway/SwayFX dynamic outputs (kanshi)
    #
    # Default: enabled with a generic "enable everything" profile so new/unknown monitors work
    # without needing an explicit per-profile layout.
    #
    # Profiles (e.g. DESK) can override this with explicit, anti-drift, hardware-ID-based layouts.
    # This is consumed by `user/wm/sway/kanshi.nix` (only when Sway module is enabled).
    swayKanshiSettings = [
      {
        profile = {
          name = "default-auto";
          # IMPORTANT: This is intentionally non-opinionated: enable all outputs and let Sway place them.
          # Profiles can override with explicit positions/scales when needed.
          outputs = [
            {
              criteria = "*";
              status = "enable";
            }
          ];
          # Keep workspaces grouped per-output deterministically.
          # Use user profile PATH (swaysome is installed by the Sway module).
          exec = [
            # IMPORTANT: start swaysome groups at 1 so group 0 (workspaces 1-10) is never used.
            # Focus-immune consolidated setup (init 1 + rearrange + group-0
            # sweep). The old swaysome-assign-groups.sh was retired 2026-09-06:
            # its `focus output` dance raced focus_follows_mouse.
            "$HOME/.config/sway/scripts/swaysome-groups-setup.sh"
          ];
        };
      }
    ];

    # Sway/SwayFX keyboard layouts (multi-language support)
    # Format: list of XKB layout codes with optional variants in parentheses
    # Example: [ "us(altgr-intl)" "es" "pl" ] → layouts: "us,es,pl", variants: "altgr-intl,,"
    swayKeyboardLayouts = [
      "us(altgr-intl)"
      "es"
      "pl"
    ];

    # Sway/SwayFX idle configuration
    swayIdleLockTimeout = 720;         # Seconds before locking screen (default: 12 min)
    swayIdleMonitorOffTimeout = 900;   # Seconds before turning off monitors (default: 15 min)
    swayIdleSuspendTimeout = 3600;     # Seconds before suspending system (default: 60 min)
    swayIdleDisableMonitorPowerOff = false; # Disable monitor power-off timeout (useful for monitors with DPMS wake issues)
    swaySmartLidEnable = false; # Context-aware lid: suspend if no ext monitor, disable display if docked

    # Power-aware idle: different timeouts for AC vs battery (laptops)
    swayIdlePowerAwareEnable = false;       # Enable power-aware swayidle (AC/battery detection)
    swayIdleDimTimeoutBat = 60;             # Battery: 1 min dim screen to 20%
    swayIdleDimPercent = 20;                # Dim brightness absolute percentage (0-100)
    swayIdleLockTimeoutBat = 180;           # Battery: 3 min lock
    swayIdleMonitorOffTimeoutBat = 210;     # Battery: 3.5 min monitors off
    swayIdleSuspendTimeoutBat = 480;        # Battery: 8 min suspend

    tmpHygieneEnable = false;        # system/hardware/tmp-hygiene.nix: wipe /tmp on boot + 3d age on Claude/opencode scratch (AINF-436)

    # Unattended dev/test box (system/hardware/devbox.nix): greetd autologin into Sway,
    # lingering user manager, hardware watchdog + panic sysctls, firmware BootNext hand-off (BootOrder-first opt-in).
    devBoxEnable = false;
    devBoxAutoLoginUser = null;      # user greetd logs straight into Sway (no password)
    devBoxEspPartUuid = null;        # PARTUUID of this install's ESP: finds its firmware entry (devbox-reboot = BootNext to it)
    devBoxBootOrderFirst = false;    # also keep that entry first in BootOrder at every boot (only when the box is the dev box's alone)

    # Hibernation (suspend-then-hibernate for laptops with LUKS-encrypted swap)
    hibernateEnable = false;            # Enable hibernate/suspend-then-hibernate
    hibernateSwapLuksUUID = null;       # LUKS UUID of encrypted swap partition
    hibernateDelaySec = 600;            # Seconds of suspend before auto-hibernate (10 min)
    hibernatePowerKeyToLogind = false;  # true: no acpid power-key handler; logind HandlePowerKey = powerKey (desktop env holds the key in-session via inhibitor) — see hibernate.nix

    # systemd stage 1 (system/hardware/kernel.nix). The scripted initrd runs `udevadm settle`
    # before the first LUKS prompt and unlocks the devices one after another; systemd-initrd
    # prompts as soon as the device node exists and unlocks in parallel (passphrase cached in
    # the kernel keyring, so still one prompt).
    nvmeApstDisable = false; # true: nvme_core.default_ps_max_latency_us=0 (APST off; not on the s2idle path when the simple-suspend quirk applies)
    nvmeNoAcpi = false;      # true: nvme.noacpi=1 (no simple-suspend quirk: NVMe stays powered in a low-power state across s2idle; X13 SN730 resume resets, AINF-478)
    initrdSystemdEnable = false;
    # LUKS unlock over SSH in the systemd initrd, LAN only (system/hardware/initrd-ssh-unlock.nix, AINF-514).
    # The host key must exist on the node before the deploy: sudo ssh-keygen -t ed25519 -N "" -C <host>-initrd -f <key>
    initrdSshUnlockEnable = false;
    bootUnlockMenuTargets = [ ];          # Hyper+Shift+Enter → "Boot unlock": [{ label; host; }] with host = ssh-hosts.nix alias
    initrdSshUnlockPort = 2222;
    initrdSshUnlockMac = "";              # permanent MAC of the LAN NIC the initrd brings up
    initrdSshUnlockAddress = null;        # static "a.b.c.d/nn" outside the DHCP pool (the initrd DUID differs from stage 2's)
    initrdSshUnlockGateway = null;
    initrdSshUnlockKernelModules = [ ];   # NIC driver(s) for that MAC, e.g. [ "r8169" "realtek" ]
    initrdSshUnlockHostKey = null;        # null = /etc/secrets/initrd/ssh_host_ed25519_key (path only, never key material)
    initrdSshUnlockAuthorizedKeys = [ ];  # people's keys only, never service keys
    initrdSshUnlockExtraLinks = [ ];      # more wired NICs: [{ mac | match = { Driver = "r8152"; }; address; kernelModules; }]
    initrdSshUnlockWifiEnable = false;    # Wi-Fi in the initrd (wpa_supplicant); the PSK/PMK file lands on the unencrypted ESP
    initrdSshUnlockWifiInterface = "";    # e.g. "wlp3s0" (same name as stage 2)
    initrdSshUnlockWifiMac = "";
    initrdSshUnlockWifiAddress = null;
    initrdSshUnlockWifiKernelModules = [ ]; # e.g. [ "mt7921e" ]
    initrdSshUnlockWifiConfig = "/etc/secrets/initrd/wpa_supplicant-initrd.conf"; # root 0600, written on the node (unlock-nas skill)
    initrdLuksPrimary = null; # mapper name of the LUKS device the others wait for (one passphrase prompt even after a typo); null = all in parallel
    initrdLuksKeyFile = null;         # e.g. "/etc/secrets/initrd/luks.key" (outside the repo, created by hand): copied into the initrd as /luks.key — /boot must live INSIDE the LUKS root (GRUB cryptodisk) for this to be safe
    initrdLuksKeyFileDevices = [ ];   # mapper names from hardware-configuration.nix that unlock with that key (fallback to passphrase)

    # Laptop power tuning (idle power reduction)
    laptopPowerTuningEnable = false;       # Master gate for laptop-power-tuning.nix
    laptopPowerTuningAggressive = false;   # Aggressive tier (PCIe ASPM force, powertop auto-tune)
    autoSuspendInhibit = false;            # Block idle auto-suspend (always-on desktop; Plasma/PowerDevil) — see system/hardware/inhibit-auto-suspend.nix
    greeterLidSuspendEnable = false;       # Suspend when the lid stays closed with no user session (logind lid=ignore + PowerDevil) — see system/hardware/greeter-lid-suspend.nix
    greeterLidSuspendDelaySec = 60;        # lid closed this long at the login screen → suspend
    greeterLidSuspendAction = "suspend";   # systemctl verb; "suspend-then-hibernate" only once resume from hibernate is tested on the machine
    greeterLidSuspendPollSec = 10;         # lid state poll interval (logind's LidClosed emits no change signal)
    greeterLidSuspendBusyUnits = [ "autoSystemDeploy.service" "autoSystemDeploy-now.service" "autoSystemUpdate.service" "autoUserUpdate.service" "home_backup.service" ]; # never suspend while one of these runs
    lidWakeResleepEnable = false; # Re-suspend when closing the lid woke an explicit suspend (LID wakes on both edges) — see system/hardware/lid-wake-resleep.nix
    amdPmcSmiQuirkProduct = null; # DMI product prefix missing from amd_pmc fwbug_list ("20XJ"): rebuilds that module with it — see system/hardware/amd-pmc-smi-quirk.nix
    usbPortDisableDevices = [ ]; # "vvvv:pppp" whose USB port is disabled on enumeration (unused WWAN stalling S3 resume, AINF-625) — see system/hardware/usb-port-disable.nix

    # Friendly names for USB audio devices that enumerate with a generic ident.
    # Keyed by ALSA card name -- get it from `cat /proc/asound/cards`. Consumed
    # by system/wm/pipewire.nix. Deliberately a global default rather than a
    # per-profile flag: the rule matches hardware, so it is inert on machines
    # where the device is not plugged in, and moving the mic to another host
    # (e.g. LAPTOP_X13) just works with no profile edit.
    audioDeviceRenames = {
      "USB PnP Audio Device" = "Fifine K669B"; # Fifine K669B mic, USB 0c76:161e
    };

    # Bluetooth USB autosuspend. The kernel runtime-suspends BT dongles after 2s
    # idle (btusb is built with enable_autosuspend=Y). On MediaTek MT7921/MT7922
    # this destabilises the link: the radio powers down mid-session and HFP/SCO
    # (headset mic) comes back desynced, forcing a headset power-cycle.
    bluetoothDisableUsbAutosuspend = false;
    bluetoothBlockDuringSleep = false; # soft-block hci* rfkills before sleep, unblock after: Intel 8265 HCI timeout froze resume +2.2 s after long S3 (AINF-482, system/hardware/bluetooth.nix)

    # RNNoise mic cleanup, consumed by system/wm/pipewire.nix. null = off.
    # Opt in per profile (not a global default like audioDeviceRenames: a chain
    # whose target is absent still publishes a silent virtual source). Shape:
    #   micNoiseSuppression = {
    #     target = "alsa_input.<...>";   # node.name of the real source
    #     nodeName = "mic_clean";        # node.name of the clean source
    #     description = "My mic (clean)";
    #     highPassHz = 90;               # optional, default 90
    #     vadThreshold = 50.0;           # optional, default 50.0
    #   };
    micNoiseSuppression = null;
    pipewireX11BellDisable = false; # drop pipewire's X11 bell module (1.6.6 segfaults when its X connection dies) — AINF-552
    pipewireRealtimeEnable = false; # PipeWire RT without xdg-desktop-portal: user in `pipewire` (@pipewire rtprio 95) + module-rt portal off; needs a reboot (system/wm/pipewire.nix)
    pipewireJackEnable = false; # deprecated in 26.11: global LD_LIBRARY_PATH libjack breaks binaries linked to another pipewire (gamescope/SDL3, AINF-712); use `pw-jack <app>`

    # Bluetooth power-on-boot override
    bluetoothPowerOnBoot = true;           # Default preserves current behavior

    # Intel GPU power tuning
    intelGpuFbcEnable = false;             # i915 framebuffer compression
    intelGpuPsrEnable = false;             # i915 panel self-refresh

    # Intel thermal daemon
    thermaldEnable = false;                # Intel proactive thermal management

    # AMD P-State driver (Zen 2+ CPUs, requires kernel 6.3+)
    amdPstateEnable = false;               # Enable amd_pstate=active kernel parameter

    # --- SwayFX vs upstream sway -------------------------------------------
    # true  -> pkgs.swayfx, and the blur/shadows/corner_radius/dim block is
    #          emitted into the config.
    # false -> pkgs.sway 1.11, and that block is omitted (it would be "unknown
    #          command" noise otherwise).
    #
    # This is a VRAM decision as much as an aesthetic one. scenefx allocates
    # four (0.4.1) or five (0.5) full-output-size framebuffers PER OUTPUT for
    # blur, unconditionally — `blur disable` frees nothing, and the allocation
    # happens whether or not any effect is on. Measured on DESK 2026-09-02,
    # nested, same config, no clients, one output: SwayFX 0.5.3 = 392.6 MiB in
    # 37 BOs vs sway 1.11 = 99.2 MiB in 16 BOs. On DESK's 3840x2160 + 2560x1440
    # pair that is ~890 MiB of the desktop's ~1190 MiB of VRAM.
    #
    # What you LOSE at false: blur, rounded corners, drop shadows, and the 10%
    # dim on inactive windows. What you KEEP: coloured focus borders
    # (client.focused is upstream, and this repo does not even override the
    # stock colours), client-side transparency (kitty/alacritty at 0.85, waybar
    # rgba — that is plain Wayland alpha), gaps, smart_borders, title_align.
    # Waybar is unchanged either way because layer_effects already disabled its
    # blur. Expect transparent terminals to read worse without blur behind
    # them; raising background_opacity compensates.
    #
    # Upgrading is NOT a way out: nixpkgs' swayfx 0.6 / scenefx 0.5 still calls
    # fx_render_pass_init_offscreen_buffers() unconditionally
    # (types/scene/wlr_scene.c:3295) and now allocates five buffers, not four.
    swayUseSwayfx = true;

    # SwayFX battery effect reduction (no-op when swayUseSwayfx = false)
    swayBatteryReduceEffects = false;      # Disable blur/shadows on battery

    # X11 clients at physical pixels (Plasma "scaled by applications" /
    # Hyprland force_zero_scaling). wlroots renders Xwayland at the output's
    # LOGICAL size and upscales it — on a 4K panel at scale 1.5 every X11
    # window (Steam, Wine launchers) is a 2560x1440 picture
    # stretched x1.5. Measured 2026-10-13 on DESK: Xwayland screen 5815x2834
    # (logical union), 1.5x smear on every X11 surface. Local patches
    # patches/wlroots-0.19-xwayland-zero-scaling.patch (xdg-output geometry
    # per client, scene-surface scale override with input mapping) and
    # patches/sway-xwayland-zero-scaling.patch (new `xwayland_zero_scaling`
    # command, X11 coordinate space = physical size at (layout - layout
    # top-left)*max_scale; the top-left at X 0,0 since 2026-11-23, SWAY-20:
    # Wine assumes the X origin is its monitors' corner, and with an empty
    # corner every unmanaged Wine popup landed on no output).
    # Costs a from-source build of wlroots + sway (~3 min). Rebuilds only
    # the profiles that set it. Needs a relogin into sway.
    swayXwaylandZeroScaling = false;
    # Xft.dpi handed to X11 clients when zero scaling is on (96 * output
    # scale); X11 has ONE DPI, so pick the main monitor's. Apps that ignore
    # Xft.dpi draw small but sharp. Written by sway itself (`xwayland_dpi`)
    # on every Xwayland start, because lazy Xwayland exits 10 s after its
    # last client and an xrdb at login is gone by the time Steam starts.
    swayXwaylandDpi = 96;
    # Local sway patch patches/sway-above-fullscreen.patch: command
    # `above_fullscreen enable|disable|toggle` makes a floating container
    # behave like a transient of the fullscreen view (drawn above it, gets
    # pointer input, focusable). For an overlay card as a Wayland
    # toplevel over the fullscreen gamescope window. Rebuilds sway
    # only; the for_window rule using it is emitted only with this flag, since
    # an unpatched sway rejects the unknown command.
    swayAboveFullscreen = false;
    # Local sway patch patches/sway-window-stacking.patch (plan
    # docs/akunito/plans/sway-waybar-per-monitor-and-zorder.md §3): peek
    # (`lift_tiled_on_press`), `pin`, `z raise|lower`, and window:move IPC
    # events for floating drag/resize. Applied after the zero-scaling and
    # above-fullscreen patches when those flags are on; applies with or
    # without them. Rebuilds sway only (a from-source sway build on a profile
    # that had none); relogin. Also emits the Hyper+wheel `z` bindings and
    # lets sway-apps render `lift_tiled_on_press` and pin rule actions.
    swayWindowStacking = false;
    # Local sway patch patches/sway-floating-gaps-drift.patch: floating windows no
    # longer drift a few px down each time the usable area changes and changes back
    # (every deploy restarts waybar; measured -4 px per restart on DESK 2026-10-15).
    # Rebuilds sway only; relogin to run it.
    swayFloatingDriftFix = false;
    # sway-apps owns the output layout (mode/pos/scale/transform/enable by
    # hardware id, xwayland_dpi) from settings.displays in the profile JSON
    # (GUI Monitors canvas, `sway-apps displays`): kanshi and the nwg-displays
    # outputs include are dropped, swayXwaylandDpi becomes the default only.
    # Needs swayAppsEnable.
    swayAppsOwnsOutputs = false;

    # Monitor management (imperative GUI approach)
    nwgDisplaysEnable = false;           # Install nwg-displays for visual monitor config
    # sway-apps: GUI + CLI for window rules and manual startup apps. When ON,
    # the for_window/assign/no_focus rules hardcoded in swayfx-config.nix are
    # NOT emitted; the config includes ~/.config/sway/sway-apps.conf instead,
    # generated from user/wm/sway/apps/{common,<ENV_PROFILE>}.json.
    swayAppsEnable = false;
    kanshiImperativeMode = false;        # User-managed kanshi config (not Nix)
    swaysomeNativeGroups = false;        # Laptops: use focus-immune swaysome init+rearrange for per-monitor workspace groups (drops focus-fragile assign-groups.sh). DESK uses swayHotplugRestoreEnable instead.

    # Font defaults - will be computed based on systemStable in flake-base.nix
    # This is just a placeholder
    fonts = [ ];

    # Server environment (DEV, TEST, PROD) - used by applications/docker to detect environment
    serverEnv = "DEV"; # Default to DEV, profiles override as needed

    # Environment profile variable - used by Claude Code for context awareness
    # This identifies which profile/machine is running, enabling remote operations
    envProfile = "unknown"; # Default, overridden per profile (e.g., "DESK", "LXC_HOME")

    # System defaults
    swapFileEnable = false;
    swapFileSyzeGB = 32;
    # Disk swap partition re-keyed at every boot (swapDevices.*.randomEncryption, plain dm-crypt, random key): nothing in it
    # survives power-off. Value = "/dev/disk/by-partuuid/<PARTUUID>" — never by-uuid/by-label: the swap signature (and its
    # UUID) is rewritten inside the mapping each boot, so the raw partition loses it. Replaces (mkForce) the swapDevices
    # that install.sh/autodeploy regenerate into hardware-configuration.nix. hibernateEnable is refused by an assertion and logind hibernate/hybrid/suspend-then-hibernate are set to "no". AINF-609.
    swapRandomEncryptionDevice = null;
    downloadBufferSize = "134217728";
    systemStateVersion = "24.11";
    systemStable = false;

    # Update defaults
    autoSystemUpdateEnable = false; # Disabled by default - stable profiles explicitly enable
    autoSystemUpdateDescription = "Auto Update System service";
    autoSystemUpdateExecStart = "/run/current-system/sw/bin/sh /home/akunito/.dotfiles/autoSystemUpdate.sh";
    autoSystemUpdateUser = "root";
    autoSystemUpdateTimerDescription = "Auto Update System timer";
    autoSystemUpdateOnCalendar = "Sat *-*-* 07:00:00"; # Weekly Saturday default
    autoSystemUpdateRetryEvery = null;        # laptops: e.g. "2h" — OnBootSec=20min + OnUnitInactiveSec + resume kick, only on AC power
    autoSystemUpdateMinIntervalHours = null;  # laptops: e.g. 144 (6 days) — skip while the last success stamp is younger
    autoSystemUpdateCallNext = [ "autoUserUpdate.service" ];

    autoUserUpdateEnable = false; # Disabled by default - stable profiles explicitly enable
    autoUserUpdateDescription = "Auto User Update";
    autoUserUpdateExecStart = "/run/current-system/sw/bin/sh /home/akunito/.dotfiles/autoUserUpdate.sh";
    autoUserUpdateUser = "akunito";

    # Restart docker containers after successful rebuild
    autoUpgradeRestartDocker = false;

    # Home-manager branch for auto-update (stable = release-25.11, unstable = master)
    autoUserUpdateBranch = "master"; # Default unstable, stable profiles override to "release-25.11"

    # Homelab docker stacks - start docker-compose stacks on boot
    homelabDockerEnable = false; # Enable systemd service for homelab docker stacks
    homelabDockerStacks = []; # Configurable stacks: [{ name = "portfolio"; path = "portfolio"; critical = true; }] (critical: post-deploy-check rollback when its containers are not all running; else warn)

    # Email notifications for auto-update failures
    notificationOnFailureEnable = false; # Enable email notifications on auto-update failure
    notificationTelegramOnFailureEnable = false; # Enable Telegram notifications on service failure (requires grafanaTelegramBotToken + grafanaTelegramChatId)
    notificationCooldownSec = 21600; # Per-service notification cooldown (seconds). Repeat failures of the SAME service within this window are suppressed (collapses restart storms + persistent-failure spam). 0 = disabled. Default 6h.
    smtpRelayHost = "192.168.8.89:25"; # Default SMTP relay host:port for Grafana/services
    notificationSmtpHost = ""; # SMTP relay host (e.g., "192.168.8.1")
    notificationSmtpPort = 25; # SMTP port (25 for relay, 587 for submission)
    notificationSmtpAuth = false; # Enable SMTP authentication
    notificationSmtpTls = false; # Enable TLS/STARTTLS
    notificationSmtpUser = ""; # SMTP username (if auth enabled)
    notificationSmtpPasswordFile = ""; # Path to file containing SMTP password
    notificationFromEmail = "noreply@localhost"; # From email address
    notificationToEmail = ""; # Recipient email address

    # Profile install invocation (used by Waybar update button)
    # Each profile should override this with the exact install.sh invocation for that profile.
    # Example: "$HOME/.dotfiles/install.sh $HOME/.dotfiles DESK -s"
    installCommand = "";

    # System packages - empty by default, profiles specify their own
    systemPackages = [ ];

    # Background package - handled in flake-base.nix with proper self reference
    # Profiles can override this if needed

    # ============================================================================
    # TAILSCALE/HEADSCALE MESH VPN
    # ============================================================================
    tailscaleEnable = false; # Enable Tailscale client
    tailscaleAdvertiseRoutes = []; # Subnets to advertise as exit routes (e.g., ["192.168.8.0/24"])
    tailscaleLoginServer = ""; # Custom login server URL (for Headscale, e.g., "https://headscale.example.com")
    tailscaleExitNode = false; # Act as exit node for internet traffic
    tailscaleAcceptRoutes = false; # Accept advertised routes from other nodes
    tailscaleAcceptDns = true; # Accept DNS from Tailscale (set false if always on LAN)
    tailscaleDnsDelegates = [ ]; # [{ domain; dns = [ ip ]; search ? false; }] -> systemd-resolved dns-delegate files (needs resolved, systemd >= 258); per-domain routing kept with tailscaleAcceptDns = false; search puts the short-name expansion on the delegate (a global search domain is expanded on the link scope and never reaches it)
    tailscaleLanAutoToggle = false; # Auto-toggle accept-routes/dns based on LAN presence (for roaming laptops)
    tailscaleLanGateway = "192.168.8.1"; # Home gateway (auto-toggle)
    tailscaleLanSubnet = "192.168.8.0/24"; # Home subnet: on-link route on a real NIC = at home (auto-toggle)
    tailscaleLanGatewayMac = ""; # Optional pfSense LAN MAC; "" = subnet match alone (auto-toggle)
    tailscaleLanRoutedSubnets = [ ]; # Subnets home advertises to the tailnet besides tailscaleLanSubnet: accept-routes stays off while one of them is on-link (table 52 outranks main and would send that venue's own LAN, resolver included, into the tunnel)
    tailscaleLanForeignWifiMetric = 0; # > 0: while the home link has no internet (public resolvers do not answer ping through it), a connected wifi that is not home gets at most this route metric at runtime and so the default route (hotspot connected by hand with the LAN still plugged, and the hotspot itself reaching the internet); given back when the home WAN answers again 90 s after its first answer. Needs firewallReversePathLoose. 0 = never touch metrics
    tailscaleLanDnsProbeResolvers = [ "1.1.1.1" "9.9.9.9" ]; # Asked directly before accept-dns goes on away; keep in step with headscaleDnsGlobal (v4 entries)
    tailscaleGuiAutostart = false; # Auto-start Tailscale GUI (trayscale) with desktop session
    tailscaleOperator = ""; # Local user allowed to control tailscaled without sudo (for GUI/CLI). "" = root-only. Set to the desktop user on GUI machines.

    # ============================================================================
    # VPS-SPECIFIC FLAGS
    # ============================================================================
    headscaleEnable = false; # Enable Headscale coordination server (VPS only)
    headscaleDomain = ""; # Public domain for Headscale (e.g., "headscale.example.com")
    headscalePort = 8080; # Internal port (nginx handles TLS on 443)
    headscaleLogLevel = "info"; # log.level: info logs one line per HTTP request; warn keeps WRN/ERR only (logs only, not CLI/metrics)
    headscaleDnsGlobal = [ "1.1.1.1" "9.9.9.9" ]; # MagicDNS default upstream (`~.`) of every accept-dns client
    headscaleExtraDnsRecords = [ ]; # Extra MagicDNS A records pushed to all clients: [{ name, type, value }] — resolved locally, works even for ACL-restricted guest nodes
    # === Plane regression suite + plane-deploy (system/app/plane-tests.nix) ===
    planeTestsEnable = false; # Install `plane-deploy` + `plane-tests` (VPS only; needs the plane + plane-dev stacks)
    # === Plane Telegram bot (system/app/plane-bot.nix) ===
    planeBotEnable = false; # Run the Plane Telegram bot daemon (VPS only; needs planeBotToken/Chats/Users from secrets)
    planeBotToken = ""; # @BotFather token of the Plane bot (secrets/domains.nix)
    planeBotChats = { }; # chat id -> { PROJECT = "topic id"; }: the ONLY scope a chat ever sees (secrets/domains.nix)
    planeBotUsers = { }; # alias -> { telegramId, email, token }: who may act and with which Plane token (secrets/domains.nix)
    planeBotSyncAlias = ""; # alias whose Plane token fills the mirror; must be a member of every project in planeBotChats
    planeBotPublicUrl = ""; # URL used in ticket links (e.g. "https://plane.akunito.com"); "" = planeApiUrl
    planeBotActiveStates = "In Progress,In Review,Todo"; # state names /status counts as active, in display order
    planeBotPollSeconds = 60; # mirror sync interval
    planeBotFullSyncMinutes = 60; # full walk (catches deletions) interval
    planeBotWebhookSecret = ""; # Plane workspace webhook secret_key; "" disables the receiver (polling only)
    planeBotWebhookPort = 8766; # receiver on 127.0.0.1; Plane reaches it as http://host.docker.internal:<port>/plane (needs WEBHOOK_ALLOWED_HOSTS in plane-aio)
    planeBotWebhookDebug = false; # dump every accepted payload to /var/lib/plane-bot/webhook-samples/
    planeBotKumaPushUrl = ""; # Uptime Kuma push-monitor URL pinged after every successful sync pass ("" = no heartbeat)
    akucraftStatusBotEnable = false; # Telegram status bot for AkuCraft Minecraft servers (VPS only; needs akucraftTelegramBotToken/ChatId in secrets)
    akucraftDiscordEnable = false; # Discord half of the bot (webhook announcements, slash commands, /ask, /invite). false = Telegram-only
    akucraftIdleStopMinutes = 45;    # stop the Minecraft server after this many minutes with no players; raise it to keep a long pregeneration alive
    akucraftStopLockReason = "";     # non-empty blocks BOTH the idle stop and the /stop command, and is shown to whoever tries
    akucraftHiddenPlayers = [ ];     # test accounts: their joins, leaves, deaths and advancements are announced nowhere
    akucraftAskEnable = false;       # Discord /ask: LLM support answered privately from the generated manifest; needs litellmEnable + litellmMasterKey in secrets
    akucraftAskModel = "akucraft-support";  # alias served by the LiteLLM gateway, never a provider model name
    akucraftAskDailyQuota = 25;      # questions per Discord user per day; the hard spend ceiling is the provider's prepaid balance, this is the friendly limit
    akucraftAskQuotaOverrides = { }; # per-player exceptions, e.g. { Akunito = 60; } — keyed by MINECRAFT name and resolved through /link, so it only applies once that player has linked
    akucraftAskMaxTokens = 3000;     # output ceiling per answer; must be generous because the model bills its reasoning as output and can spend the lot thinking, returning nothing
    akucraftAskHistoryTurns = 10;    # previous /ask exchanges replayed so players can follow up; 0 disables conversation memory
    akucraftAskHistoryTtlHours = 24; # a conversation expires after this, so stored player questions do not accumulate
    akucraftAskThreads = true;       # /ask answers in a PRIVATE thread the player keeps typing in, instead of a one-shot ephemeral reply; needs the Discord MESSAGE CONTENT intent, and degrades to the old behaviour without it
    akucraftAskThreadArchiveMinutes = 1440; # Discord only accepts 60, 1440, 4320 or 10080
    akucraftAskGuideMaxChars = 6000; # published guides ride in EVERY question's prompt, so cap the total rather than the count
    akucraftAskSearch = true;        # let /ask keyword-search the Minecraft channels for context when a question overlaps with what was said; nothing is stored; same intent requirement as akucraftAskThreads
    akucraftAskSearchMessages = 300; # how far back to scan per channel
    akucraftAskSearchHits = 6;       # how many matching messages reach the prompt
    wireguardServerEnable = false; # Enable WireGuard point-to-point backup tunnel (VPS <-> pfSense)
    wireguardServerPort = 51820; # WireGuard listen port
    wireguardServerIp = "172.26.5.155/24"; # WireGuard tunnel IP
    wireguardServerPrivateKeyFile = "/etc/secrets/wireguard/private.key"; # Path to WG private key
    wireguardServerPeers = [ ]; # List of WG peers: [{ publicKey, presharedKeyFile?, allowedIPs, persistentKeepalive? }]
    # AINF-497: true = wg0 is a trustedInterface (every listener reachable from the tunnel). false = only the
    # ports below (+ ICMP) are accepted on wg0; the VPS lists ssh (recovery path) and tailscale 41641/udp.
    wireguardServerTrustInterface = true;
    wireguardServerMetricsEnable = false; # prometheus-wireguard-exporter on 127.0.0.1:9586 (scraped as job "wireguard" by grafana.nix)
    wireguardServerAllowedTCPPorts = [ ];
    wireguardServerAllowedUDPPorts = [ ];
    vpsBackupSyncEnable = false; # Enable rsync database/nextcloud backups to TrueNAS over Tailscale
    egressAuditEnable = false; # Enable daily outbound connection audit (SEC-AUDIT-04)
    postfixRelayEnable = false; # Native Postfix relay via SMTP2GO (VPS only)
    postfixRelaySmtpUser = ""; # SMTP2GO username for Postfix relay
    postfixRelaySmtpPassword = ""; # SMTP2GO password for Postfix relay
    # AINF-493: senders a rootless container (seen as 127.0.0.1) may relay as; everything else from
    # 127.0.0.1 gets "554 Relay access denied". Host clients use 127.0.0.2 (mynetworks) and are exempt.
    postfixRelayContainerSenders = [ ];
    postfixRelayClientMessageRateLimit = 60; # messages per anvil_rate_time_unit (1 h) per non-mynetworks client
  } // priv.systemSettings;

  userSettings = {
    # User defaults
    email = "owner@example.com";
    extraGroups = [
      "networkmanager"
      "wheel"
    ];

    # Theme and WM defaults
    theme = "miramare";
    wm = "plasma6";
    wmType = "wayland"; # Will be computed from wm

    # Keyboard: when using the us(intl) dead-keys layout, make the acute dead key
    # (') compose accented VOWELS only. dead-acute + consonant falls back to a
    # literal "'X" so English contractions (let's, don't, we've) type normally
    # instead of producing Polish ś/ć/ń/ź. Writes a ~/.XCompose override.
    usIntlApostropheComposeFix = false;

    # Feature flags
    dockerEnable = true;
    dockerRootlessEnable = false; # Rootless Docker (VPS, NAS, workstations); coexists with dockerEnable (hybrid, as on NAS_PROD)
    dockerRootRequiresSudo = false; # Workstations (AINF-407): user NOT in the root-equivalent docker group; root daemon socket-activated, reached via sudo only
    virtualizationEnable = true;
    # Primary user NOT in libvirtd; qemu:///system read-write asks for an admin password (polkit AUTH_ADMIN_KEEP) instead
    # of the module's silent group YES (system/app/virtualization.nix). DESK_A first; after its hand tests DESK (win11 VM:
    # view.sh's virt-viewer will prompt, vm.py uses sudo -n virsh), LAPTOP_A, LAPTOP_YOGA, DESK_VMDESK, DESK_A_DEV.
    libvirtPolkitAuth = false;
    qemuGuestAddition = false;

    protongamesEnable = false;
    starcitizenEnable = false;
    GOGlauncherEnable = false;
    winePinsEnable = false; # Pinned Wine/GE-Proton pins 2-5 next to the gaming Wine (user/app/wine-pins, docs/user-modules/wine-pins.md)
    winePin1Enable = false; # Pin 1 from the private repo akunito/wine-pin1 (built on first use)
    gamingStackPinEnable = false; # AINF-615: pinned GE-Proton + umu runtime from user/app/games/gaming-pins.nix (Lutris default, umu no auto-update, Steam compat tool); needs protongamesEnable
    lutrisSharedLibraryRegistry = null; # AINF-623: path to a games registry (list of { slug name dir exe; cover? banner? … }) → yml + pga.db row + cover/banner for this user
    lutrisPrefixFixed = ""; # AINF-623: "" = per-game prefix ~/Games/<slug>; else one prefix for every registry game (aga: her umu-default)
    gameSavesSyncEnable = false; # AINF-579: Unison ~/GameSaves <-> NAS hub (user/app/games/gamesaves-sync.nix): timer 10 min + when user@ stops (shutdown; also logout without linger)
    gameSavesSyncHub = ""; # hub name on the NAS (gameSavesHubKeys.<hub>); one per person: Diego's machines share "akunito"
    gameSavesSyncHost = "100.64.0.1"; # NAS_PROD over the tailnet (DESK_A is at another site)
    gameSavesSyncHostUser = "akunito"; # login on the NAS: the NAS sshd allows only its own userSettings.username (system/security/sshd.nix) and every hub key sits in that user's authorized_keys (the hub is chosen by the key, not by this user); aga's client must log in as akunito too
    # NAS_PROD host key, pinned for the sync (same as secnewsKnownHosts, read 2026-11-05)
    gameSavesSyncHostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIL8TToBHx5I6zSm3tGuQhyw+G/zaC8heMoD5R8LaFX1T";
    dolphinEmulatorPrimehackEnable = false;
    steamPackEnable = false;
    rpcs3Enable = false;
    gamesLightEnable = false; # Light gaming: controller tools (qjoypad, antimicrox, gamepad-tool), libfaketime; emulators need emulatorsEnable
    emulatorsEnable = false; # 2026-10-21 AINF-446: RetroArch+cores, Pegasus, Dolphin-Primehack, RPCS3 (inside gamesLightEnable; primehack/rpcs3 also need their own flags). Flip to true to bring the emulators back.
    vkbasaltEnable = false; # vkBasalt Vulkan post-processing (CAS sharpening) — opt-in per game via ENABLE_VKBASALT=1
    plasmaTmuxEnable = false; # Plasma: also import user/app/terminal/tmux.nix (Sway always does; kitty already starts kitty-tmux)
    plasmaGamingOverlaysEnable = false; # Plasma: also import mangohud.nix + vkbasalt.nix (Sway always does; vkBasalt still needs vkbasaltEnable)
    plasmaSwayKeysEnable = false; # Plasma: Sway keys (AINF-610): KWin app-toggle script from sway-apps common.json + Hyper on KWin/Plasma actions + Alt-drag (AINF-618) + 10 desktops; every activation writes kglobalshortcutsrc/kwinrc and, in a running session, pushes the keys to kglobalacceld over D-Bus and reloads the KWin script
    plasmaDevToolsEnable = false; # Plasma: test tooling (plasma-sdk, kdotool, imagemagick, ydotool) for developing desktop changes on the machine
    plasmaFocusFollowsMouseEnable = false; # Plasma: KWin focus follows mouse without raising, click raises (AINF-632, like Sway focus_follows_mouse yes); every activation writes kwinrc [Windows] and, in a running session, calls KWin reconfigure
    plasmaActiveBorderEnable = false; # Plasma: Sway-style focus border (AINF-633): kde-rounded-corners KWin effect, square, 2 px #285577 active / #222222 inactive, none in fullscreen, plus a JS effect repainting on activation and a plasma-workspace/env login guard that disables the C++ effect while the system KWin is not the one it was built for; the first activation needs a re-login. Turning it off leaves kwinrc [Round-Corners] + [Plugins] keys (inert) and breezerc [Common] OutlineIntensity/RoundedCorners/OutlineEnabled at the effect's hard-coded Breeze defaults
    plasmaKeydCapsWidgetEnable = false; # Plasma: panel widget showing/toggling Caps = Hyper/Esc for the current session (needs systemSettings.keydCapsPerSession + keydCapsToggleUsers; added to the panel by hand once)
    terminalThemePlasmaEnable = false; # Plasma: kitty colours + tmux status pills from themes/<theme> base16 yaml, kitty without KWin title bar (no stylix; AINF-620)

    # Package module feature flags
    userBasicPkgsEnable = true; # Enable basic user packages (browsers, office, communication, etc.)
    flatpakEnable = true; # 2026-10-21 AINF-446: flatpak (HM package + services.flatpak + Sway "Flatpak: Update" menu + Vivaldi-flatpak entry); DESK opts out
    userThunderbirdEnable = true; # Thunderbird mail client (part of userBasicPkgs; opt out per profile)
    userChromiumEnable = true; # Chromium (part of userBasicPkgs; opt out per profile)
    userTeamsEnable = true; # teams-for-linux (part of userBasicPkgs; opt out per profile, AINF-613 DESK_A_AKU)
    # Private files by default for this HM user (AINF-609): umask 077 in every shell (hm-session-vars + bashrc) and
    # TMPDIR = ~/.cache/tmp (0700, aged 10 d by the user tmpfiles timer; on disk, not $XDG_RUNTIME_DIR: Wine/umu
    # extraction fills that small tmpfs). The systemd --user manager's UMask is system side: extraLoginUsers.*.umask.
    userPrivateFilesEnable = false;
    userExodusEnable = false; # Exodus crypto wallet, native (part of userBasicPkgs; opt in per profile)
    userNixGcEnable = false; # Weekly user nix-gc timer (HM nix.gc): prunes this user's profile generations older than 14d, which root's nix-gc never touches (AINF-437)
    syncthingEnable = false; # RETIRED 2026-10-01: Nextcloud + Immich + Plane replaced it; the VPS instance's phones last synced 2025-12 / 2026-07. true = user service + package back
    userAiPkgsEnable = false; # Enable AI & ML packages (ollama, openai-whisper)
    openCodeEnable = false;   # OpenCode terminal coding agent (local GPU, NAS, DeepSeek launchers) — see user/app/opencode/opencode.nix
    userMediaRecordingEnable = false; # OBS Studio, HandBrake, ffmpeg-full (screen recording)
    userGamedevPkgsEnable = false; # Game dev tools (Godot 4)
    rangerFullPreviewEnable = false; # Enable heavy ranger preview deps (fontforge, djvulibre, calibre, etc.)
    gamesEnable = false; # Master gate for gaming submodules (must be true for any gaming packages)

    # === Shell Customization ===
    starshipEnable = true; # Enable Starship cross-shell prompt with Nerd Font symbols
    starshipHostStyle = "bold white"; # Color for username@hostname in starship prompt (per-profile customization)

    # Git defaults
    gitUser = "akunito";
    gitEmail = "owner@example.com";

    # Tmux session persistence (tmux-continuum + resurrect + kitty-tmux wrapper)
    # When true: systemd.user timer saves every 5 min, ExecStop saves on shutdown,
    # kitty-tmux wrapper restores sessions on cold boot. Enabled by personal profiles.
    tmuxPersistenceEnable = false;

    # Daneel (user/app/daneel/daneel.nix): every machine's Claude sessions in the tmux bar + `prefix g` (wherever tmux.nix is imported)
    daneelEnable = false;
    daneelSettings = { }; # its config: { self.name = "desk"; hosts.x13.ssh = "…"; }; no hosts = this machine alone, no ssh

    # AINF-703 user/app/test-automation: diego-notify (DESK desktop + Telegram), realme-check, test-host (DESK/X13/DESK_A
    # busy-ness + leases on the VPS). Docs: docs/akunito/infrastructure/services/test-automation.md
    testAutomationToolsEnable = false;

    # Application defaults
    browser = "vivaldi";
    spawnBrowser = "vivaldi";

    # Zen Browser, installed ALONGSIDE `browser` (does not take over MIME
    # handlers). See user/app/browser/zen.nix.
    zenBrowserEnable = false;
    webPanelEnable = false; # user/app/webpanel: chrome-less single-page WebKitGTK window (sway-apps shortcut + floating rule per profile)
    webPanelDefaultOutput = ""; # first-launch output of webpanel (make/model/connector substring); later launches restore the saved geometry
    # Directory name of the Zen profile under ~/.zen. Machines migrated from an
    # existing install must name their EXISTING directory here, otherwise the
    # module adopts nothing and Zen starts on an empty profile. Fresh machines
    # can leave the default and let Zen create it.
    zenProfileDir = "default";
    # Zen takes over the http/https handlers, the Spotify URL router,
    # DEFAULT_BROWSER and $BROWSER (see profiles/work/home.nix — $BROWSER is a
    # handler path of its own and has to be flipped with the MIME defaults, or
    # everything that shells out to it keeps opening the old browser).
    # Vivaldi stays installed and launchable, it just stops owning them — both
    # modules declaring the same MIME keys would collide.
    #
    # Enabled by both Sway machines (DESK, LAPTOP_X13); the Plasma profiles
    # stay on Vivaldi. Kept false here so profiles opt in explicitly.
    zenIsDefaultBrowser = false;
    # Ship the Sine mod-manager bootloader inside the Zen wrapper, so the
    # `sine-web-panels` mod can restore the Vivaldi-style sidebar web panels
    # that Zen removed in 1.11b. Requires zenBrowserEnable.
    zenSineEnable = false;
    # zen.folders.owned-tabs-in-folder: a tab duplicated from, or opened by
    # (Ctrl+click, target=_blank, "new tab below"), a tab that lives in a Zen
    # folder is pinned and placed in that folder instead of landing unpinned
    # in the regular tab area. Upstream default false, no Settings toggle.
    # Goes through user.js, so about:config edits revert at the next start;
    # set false on a profile to opt out (then flip it once in about:config,
    # the value already copied to prefs.js does not revert by itself).
    zenFoldersOwnedTabs = true;
    # Auto Tab Discard extension installed + configured by browser policy: unloads
    # background tabs after 10 min (user/app/browser/zen.nix). Not removable from Zen.
    zenTabDiscardEnable = false;
    # Open open.spotify.com links in the Spotify app instead of the browser
    # (URL router wrapped into vivaldi-stable.desktop; see user/app/browser/vivaldi.nix)
    spotifyUrlHandlerEnable = false;
    defaultRoamDir = "Personal.p";
    term = "kitty";
    font = "Intel One Mono";
    fontPkg = pkgs.intel-one-mono;
    editor = "nano";
    fileManager = "ranger"; # "ranger", "dolphin", or "nemo"

    # Home packages - empty by default, profiles specify their own
    homePackages = [ ];

    # ZSH prompt defaults
    zshinitContent = ''
      # Keybindings for Home/End/Delete keys
      bindkey '\e[1~' beginning-of-line     # Home key
      bindkey '\e[4~' end-of-line           # End key
      bindkey '\e[3~' delete-char           # Delete key

      # Multi-line editing with Shift+Enter
      # Create a custom widget to insert a literal newline
      insert-newline() {
        LBUFFER="$LBUFFER"$'\n'
      }
      zle -N insert-newline

      # Bind Shift+Enter to insert newline (various terminal escape sequences)
      bindkey '^[[13;2u' insert-newline    # Kitty, Alacritty, WezTerm (CSI u mode)
      bindkey '^[[27;2;13~' insert-newline # Some other terminals
      bindkey '^[OM' insert-newline        # Alternative sequence

      # For tmux: enable focus events and extended keys
      if [[ -n "$TMUX" ]]; then
        bindkey '^[[13;2u' insert-newline
      fi

      PROMPT=" ◉ %U%F{magenta}%n%f%u@%U%F{magenta}%m%f%u:%F{yellow}%~%f
      %F{green}→%f "
      RPROMPT="%F{red}▂%f%F{yellow}▄%f%F{green}▆%f%F{cyan}█%f%F{blue}▆%f%F{magenta}▄%f%F{white}▂%f"
      [ $TERM = "dumb" ] && unsetopt zle && PS1='$ '
    '';

    # SSH config defaults
    sshExtraConfig = ''
      # sshd.nix -> programs.ssh.extraConfig
      Host github.com
        HostName github.com
        User akunito
        IdentityFile ~/.ssh/id_ed25519 # Generate this key for github if needed
        AddKeysToAgent yes
    '';

    # Version
    homeStateVersion = "24.11";

    # Editor spawn command - computed from editor and term
    spawnEditor = "exec kitty -e nano"; # Will be computed
  } // priv.userSettings;
}
