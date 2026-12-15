# LAPTOP_X13 Profile Configuration (nixosx13aku)
# ThinkPad X13 Gen 2 AMD — replaces LAPTOP_L15
# Inherits from LAPTOP-base.nix with machine-specific overrides

let
  base = import ./LAPTOP-base.nix;
  # Import secrets for database credentials
  secrets = import ../secrets/domains.nix;
in
{
  # Flag to use rust-overlay
  useRustOverlay = false;

  systemSettings = base.systemSettings // {
    hostname = "nixosx13aku";
    giteaClientEnable = true; # AINF-505: Gitea host keys in known_hosts (origin = Gitea)
    profile = "personal";
    envProfile = "LAPTOP_X13"; # Environment profile for Claude Code context awareness
    installCommand = "$HOME/.dotfiles/install.sh $HOME/.dotfiles LAPTOP_X13 -s -u";
    gpuType = "amd";

    # Keyboard: US International WITH DEAD KEYS (not altgr-intl). Same as DESK.
    # Accents on the same key, no AltGr: ' then a = á, " then u = ü, ~ then n = ñ.
    # ' " ` ^ ~ are dead keys: for a literal one type the key then SPACE
    # (e.g. let's = l e t ' space s). ' + s/c/n/z compose Polish ś/ć/ń/ź, so the
    # space is required for apostrophes too. es/pl kept as switchable fallbacks.
    swayKeyboardLayouts = [
      "us(intl)"
      "es"
      "pl"
    ];

    # Pin system base to nixos-25.11 (stable). pkgs resolves to pkgs-stable on
    # this profile; user-facing apps still come from pkgs-unstable.X explicit
    # pins (Vivaldi, OBS, IDEs, dev runtimes, etc.). DESK stays on unstable
    # for now — flip it after LAPTOP_X13 soaks for a week.
    systemStable = true;

    # i2c modules removed - add back if needed for lm-sensors/OpenRGB/ddcutil
    kernelModules = [ ];

    # Security
    fuseAllowOther = false;
    pkiCertificates = [ ];
    # GUI askpass: popup password dialog when sudo has no terminal (e.g., Claude Code)
    sudoAskpassEnable = true;
    sudoTimestampTimeoutMinutes = 180;

    # SSH agent sudo authentication
    # Allows passwordless sudo when connected via SSH with agent forwarding (-A)
    # Local sessions without SSH agent still require password
    sshAgentSudoEnable = true;
    sshAgentSudoKeys = with import ../lib/agent-sudo-keys.nix; [ desk x13 w11 desk_a ]; # AINF-663
    sshAgentSudoOwnKeys = true; # AINF-663 K: sudo by agent reads only the keys above (rolled out 2026-12-11, runbook-k step 5)
    sshKnownHosts.desk_a = {
      hostNames = [ "100.64.0.11" ]; # AINF-663: Daneel's poller never accepts a host key by itself
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIypWbXN/zqRPWWDMLm+Cz++CHW0ebzfheDH2GlDXq9P";
    };
    sshKnownHosts.desk = {
      hostNames = [ "100.64.0.5" ];
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICu6g7F6YXrdm1uyc8GUD6J+bsbVM3DX1y/inwS5CkzG";
    };

    # Backups
    homeBackupEnable = true;
    homeBackupOnCalendar = "0/6:00:00";
    homeBackupCallNextEnabled = false;
    nfsBackupEnable = true;

    # Network
    ipAddress = "192.168.8.92";
    wifiIpAddress = "192.168.8.93";
    nameServers = [
      "192.168.8.1"
      "192.168.8.1"
    ];
    resolvedEnable = false;

    # Firewall
    allowedTCPPorts = [ 9100 ]; # prometheus workstation exporter
    allowedUDPPorts = [ ];

    # Dual-homed (dock ethernet + wifi, both on 192.168.8.0/24) AND running
    # Tailscale with accept-routes on, while pfSense advertises 192.168.8.0/24
    # as a subnet route. Strict reverse-path filtering therefore treated EVERY
    # LAN neighbour as spoofed: `ip rule` 5270 sends the reverse lookup to
    # table 52, which answers "192.168.8.0/24 dev tailscale0", so packets that
    # really arrived on the dock NIC were dropped in mangle PREROUTING.
    # Symptoms: DESK could not ping or SSH this machine over the LAN at all,
    # and Tailscale never found a direct path — every byte, including nix
    # cache pulls from DESK, went over the Frankfurt DERP relay.
    firewallReversePathLoose = true;

    # Docker (AINF-407 R2): rootless is the default daemon; the root daemon is
    # sudo-only. The backstop below still guards whatever the root daemon
    # publishes (it also turns its userland proxy off). Interfaces: wifi, the
    # built-in NIC, the Thunderbolt-dock USB ethernet, and tailscale0.
    dockerFirewallEnable = true;
    dockerFirewallExternalInterfaces = [ "wlp3s0" "enp2s0f0" "enp5s0f3u1u4u5" "tailscale0" ];
    dockerRootlessHostLoopback = false; # containers must not reach the host's 127.0.0.1
    dockerRootlessKrunEnable = true;    # REA sandbox (AINF-408): `--runtime krun`
    reaSandboxEnable = true;            # rea-case / rea-cli / rea-claude (AINF-408)

    # Pull prebuilt paths from DESK's harmonia cache before cache.nixos.org
    # (priority 30 vs 40). Reachable over Tailscale, so it works off-LAN too.
    # Extra substituter only — cache.nixos.org stays, and fallback +
    # connect-timeout mean a sleeping DESK costs seconds, never a failed build.
    # This machine is the reason the cache exists: 62 commits of drift meant
    # rebuilding bitwarden-desktop/nextcloud-client/voxtype from source.
    # DESK (NixOS) and DESK_W11 (same box booted into Windows) — whichever is up
    # serves; scripts/warm-binary-caches.sh drops the one that does not answer.
    # AINF-505: VPS_PROD build farm first (always on), DESK second; DESK_W11 dropped (off → 5 s timeout per path).
    nixBinaryCacheSubstituters = [ "http://100.64.0.6:5000" "http://100.64.0.5:5000" ];
    nixBinaryCachePublicKeys = [
      "vps-prod-1:dERqEIFT2BO/WX8nubyKmFtInYDt7yjXsVCbnVUkMcs="
      "nixosaku-1:a1t91oU1udPpLWvLr8lWwj2kS5a7lPxhH38p094Ps+s="
      "nixosw11aku-1:AvlQDaw4z34O5P0zgBMmXJKdFN7D4uv/82hCXTWsVqM="
    ];

    # NFS nofail safety net (prevents boot hang when TrueNAS is unreachable)
    disk3_enabled = true;
    disk3_name = "/mnt/NFS_media";
    disk3_device = "192.168.20.200:/mnt/ssdpool/media";
    disk3_fsType = "nfs4";
    disk3_options = [
      "nofail"
      "x-systemd.device-timeout=5s"
    ];
    # disk4 (emulators) and disk5 (library) removed — datasets no longer exist on TrueNAS,
    # data lives on VPS (romm-library, calibre-library). See IAKU-247.
    disk4_enabled = false;
    disk5_enabled = false;
    disk8_enabled = true;
    disk8_name = "/mnt/NFS_Backups";
    disk8_device = "192.168.20.200:/mnt/ssdpool/workstation_backups";
    disk8_fsType = "nfs4";
    disk8_options = [
      "nofail"
      "x-systemd.device-timeout=5s"
    ];
    disk9_enabled = true;

    # NFS client
    #
    # The NAS is addressed as 100.64.0.1 (Tailscale) and NOT 192.168.20.200:
    # this machine lives on 192.168.8.x and the storage VLAN is firewalled from
    # there, exactly as LAPTOP_A already documents. Copying DESK's address here
    # looked like alignment and was not — DESK reaches the NAS directly because
    # it has a leg on that VLAN (bond0.100, 192.168.20.96) and nothing else
    # does. Measured 2026-09-04: ping to 192.168.20.200 was 100% loss from
    # here, and `ls /mnt/NFS_media` took 15s to fail — silently, for as long as
    # these entries have existed.
    #
    # Requires this machine's tailnet IP 100.64.0.8 in the NAS exports.
    nfsClientEnable = true;
    nfsMounts = [
      {
        what = "100.64.0.1:/mnt/ssdpool/media";
        where = "/mnt/NFS_media";
        type = "nfs";
        options = "noatime,rsize=1048576,wsize=1048576,nfsvers=4.2,tcp,soft,retrans=3,timeo=50";
      }
      # library and emulators NFS mounts removed — datasets no longer exist (IAKU-247)
      {
        what = "100.64.0.1:/mnt/ssdpool/workstation_backups";
        where = "/mnt/NFS_Backups";
        type = "nfs";
        options = "noatime,rsize=1048576,wsize=1048576,nfsvers=4.2,tcp,soft,retrans=3,timeo=50";
      }
      {
        what = "100.64.0.1:/mnt/extpool/downloads";
        where = "/mnt/NFS_downloads";
        type = "nfs";
        options = "noatime,rsize=1048576,wsize=1048576,nfsvers=4.2,tcp,soft,retrans=3,timeo=50";
      }
        # DESK's two Games drives, read-write. Addressed by bond0 (192.168.8.97)
        # and not eno1 (.99) on purpose: the bond is the 10 GbE path and eno1 is
        # the 1 GbE Realtek with a history of carrier flaps. Copying a game is
        # exactly when that difference shows.
        {
          what = "192.168.8.97:/mnt/DATA/Games";
          where = "/mnt/DESK_Games_DATA";
          type = "nfs";
          options = "noatime,rsize=1048576,wsize=1048576,nfsvers=4.2,tcp,soft,retrans=3,timeo=50";
        }
        {
          what = "192.168.8.97:/mnt/DATA_SATA3/Games";
          where = "/mnt/DESK_Games_SATA3";
          type = "nfs";
          options = "noatime,rsize=1048576,wsize=1048576,nfsvers=4.2,tcp,soft,retrans=3,timeo=50";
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
        where = "/mnt/NFS_media";
        automountConfig = {
          TimeoutIdleSec = "600";
        };
      }
      # NFS_library and NFS_emulators automounts removed (IAKU-247)
      {
        where = "/mnt/NFS_Backups";
        automountConfig = {
          TimeoutIdleSec = "600";
        };
      }
      {
        where = "/mnt/NFS_downloads";
        automountConfig = {
          TimeoutIdleSec = "600";
        };
      }
      {
        where = "/mnt/DESK_Games_DATA";
        automountConfig = {
          TimeoutIdleSec = "600";
        };
      }
      {
        where = "/mnt/DESK_Games_SATA3";
        automountConfig = {
          TimeoutIdleSec = "600";
        };
      }
      {
        where = "/mnt/DESK_W11_Games_DATA";
        automountConfig = {
          TimeoutIdleSec = "600";
        };
      }
      {
        where = "/mnt/DESK_W11_Games_SATA3";
        automountConfig = {
          TimeoutIdleSec = "600";
        };
      }
    ];
    # Now mounting from two servers that are routinely off: the NAS sleeps
    # 23:00-16:00 and DESK gets rebooted. A share left mounted when its server
    # goes away blocks every process that stats it, and the idle timeout above
    # cannot clear it — the expiry umount comes back EBUSY. See
    # system/hardware/nfs_client.nix, which now reaps stale mounts automatically.

    # SSH
    secnewsInventoryEnable = true; # AINF-533: local inventory for the security news pipeline
    secnewsPipelineEnable = true; # AINF-533: daily security news run (user timer 08:30, lock on the VPS)
    authorizedKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB4U8/5LIOEY8OtJhIej2dqWvBQeYXIqVQc6/wD/aAon owner@example.com" # Desktop
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAwUXqQXLaKW/WjsZ95fjHKU7sIhNEeqW685TbsrePiK owner@example.com" # Laptop (X13)
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIkhQOHvPAXzA41MYcRBC6Vnv15FDgaFljWVrXoSwk1t akunito@DESK_W11" # DESK_W11 (NixOS-WSL on the DESK box)
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJry3ebbc9eblqUUk/vpoguEtCgapOCO4z98wGuoQSEb akunito@nixosagadesk" # DESK_A akunito (passphrase; AINF-608)
    ];

    # Printer & Scanner
    servicePrinting = true;
    networkPrinters = true;
    serviceScannerEnable = true;

    # Lid behavior: managed by swaySmartLidEnable (from LAPTOP-base.nix)
    lidWakeResleepEnable = true;
    amdPmcSmiQuirkProduct = "20XJ"; # 10.25 s stall at every resume
    # Power button: suspend (from LAPTOP-base.nix)
    # Logind lid settings: "ignore" (handled by Sway bindswitch)

    # Sleep mode: AMD Zen 3 X13 Gen 2 supports s2idle
    MEM_SLEEP_ON_AC = "s2idle";
    MEM_SLEEP_ON_BAT = "s2idle";

    # Disable USB autosuspend: on the Thunderbolt dock, autosuspend resets the
    # dock + its USB-ethernet adapter, re-enumerating the USB tree and dropping
    # the NIC (intermittent network loss). Default stays 1 for other laptops.
    USB_AUTOSUSPEND = 0;

    # LUKS2 swap partition nvme0n1p3 (33.2 GiB > 30 GiB RAM), present since install but never wired
    # (AINF-479). systemd stage 1 since 2026-10-26 (AINF-512): luks-swap waits for the root unlock (initrdLuksPrimary)
    # and reuses its passphrase from the kernel keyring → one prompt (reusePassphrases was the scripted-initrd way).
    hibernateSwapLuksUUID = "ab4770ea-5df7-4ac7-ab4a-b3169540d02c";
    # AINF-548 test bed: zswap in front of luks-swap (DESK keeps zram for now, 2026-11-16). Resume guard from LAPTOP-base.
    zswapEnable = true;
    initrdSystemdEnable = true;
    initrdLuksPrimary = "luks-c479e906-66ae-444b-b4a8-4340a7db749a"; # cryptroot
    # LUKS unlock over SSH in the initrd from DESK, at home (AINF-514): `ssh x13-unlock` (Wi-Fi .114) / `x13-unlock-wired` (.112).
    # Wi-Fi: wpa_supplicant with the home PMK from /etc/secrets/initrd/wpa_supplicant-initrd.conf (scripts/initrd-wifi-secret.sh;
    # on the unencrypted ESP — accepted 2026-10-26). Away from home it just keeps scanning; the console prompt is immediate.
    initrdSshUnlockEnable = true;
    initrdSshUnlockMac = "6c:24:08:bf:7c:be";        # enp2s0f0 built-in (r8169)
    initrdSshUnlockAddress = "192.168.8.112/24";
    initrdSshUnlockGateway = "192.168.8.1";
    initrdSshUnlockKernelModules = [ "r8169" "realtek" ];
    # USB dock NIC (r8152, plain USB — no Thunderbolt controller on X13 Gen 2 AMD): matched by driver, same address
    initrdSshUnlockExtraLinks = [ { match = { Driver = "r8152"; }; address = "192.168.8.112/24"; kernelModules = [ "r8152" ]; } ];
    initrdSshUnlockWifiEnable = true;
    initrdSshUnlockWifiInterface = "wlp3s0";
    initrdSshUnlockWifiMac = "30:03:c8:ca:8b:27";     # mt7921e
    initrdSshUnlockWifiAddress = "192.168.8.114/24";
    initrdSshUnlockWifiKernelModules = [ "mt7921e" ];
    initrdSshUnlockAuthorizedKeys = [ # Diego's DESK + X13 keys only
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB4U8/5LIOEY8OtJhIej2dqWvBQeYXIqVQc6/wD/aAon owner@example.com"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAwUXqQXLaKW/WjsZ95fjHKU7sIhNEeqW685TbsrePiK owner@example.com"
    ];
    # vfat /boot was generated with fmask=0022 → bootctl "random-seed … world accessible" (AINF-479).
    bootEspPrivate = true;
    # WD PC SN730 (fw 11170101) resets with "persistent internal error" on every s2idle resume (AINF-478):
    # it recovers in the same second, so it stays as is. nvmeNoAcpi = true HUNG the machine on the first
    # s2idle resume (2026-10-23 18:46: journal ends at "PM: suspend entry", frozen screen, no network) — never again.

    # Suspend/resume debug instrumentation
    suspendDebugEnable = true;

    # System packages
    systemPackages = pkgs: pkgs-unstable: [
      # No additional LAPTOP_X13-specific packages needed - all in modules
    ];

    # ============================================================================
    # SOFTWARE & FEATURE FLAGS - Centralized Control
    # ============================================================================

    # === Desktop Environment ===
    enableSwayForDESK = false; # Not needed when wm = "sway" (no dual-WM setup)

    # Upstream sway rather than SwayFX. On DESK this is a VRAM decision; here it
    # is a straight performance one, and the case is stronger. scenefx allocates
    # four full-output-size framebuffers per output for blur UNCONDITIONALLY —
    # `blur disable` does not stop it — and on an APU those come out of the same
    # DDR the CPU is using, not out of a dedicated card. Every blur pass then
    # spends iGPU time and memory bandwidth, both of which are the scarce
    # resources on this machine and both of which cost battery.
    #
    # Lost: blur, rounded corners, shadows, inactive-dim. Kept: coloured focus
    # borders and client-side transparency — both upstream features, verified
    # against sway 1.11's command table. See lib/defaults.nix for the full note.
    #
    # NOT YET DEPLOYED HERE — the machine was off on 2026-09-02. It takes effect
    # on the next install.sh, and needs a logout/login after it.
    swayUseSwayfx = false;
    swayAppsEnable = true; # Window rules + startup apps GUI/CLI (Hyper+s); rules live in user/wm/sway/apps/
    # Peek / pin / z-order (patches/sway-window-stacking.patch, SWAY-6/7).
    # First from-source sway build on this machine (~2 min).
    swayWindowStacking = true;
    # Floaters stay put across waybar restarts/deploys (patches/sway-floating-gaps-drift.patch).
    swayFloatingDriftFix = true;
    # Workspaces are pinned to monitors by hardware id from sway-apps' monitors
    # table (LAPTOP_X13.json: built-in panel = group 1, dock monitor = group 2),
    # the same model as DESK. That rules out swaysome's position-based
    # init/rearrange (it would renumber against the pins on every hotplug), so
    # the LAPTOP-base default is overridden here. Sway's own pins handle the
    # placement; `sway-apps monitors fix-orphans` runs once at login for the
    # group-0 workspace sway creates by default.
    swaysomeNativeGroups = false;
    # Output layout in LAPTOP_X13.json settings.displays (sway-apps, by hardware
    # id); kanshi + the nwg-displays include are off. The lid script still
    # disables/enables eDP-1 with swaymsg; sway-apps never saves that state.
    swayAppsOwnsOutputs = true;
    # X11 at physical pixels (local wlroots + sway patches, from-source build,
    # relogin). DPI = round(96 x 1.1), the panel's scale (1920x1200 at 1.1).
    swayXwaylandZeroScaling = true;
    swayXwaylandDpi = 106;
    goaCalendarEnable = true; # GNOME Online Accounts + gnome-calendar + Waybar widget (click opens calendar.google.com in default browser)
    autoSystemDeployEnable = false; # Diego's dev laptop: deploys only by hand via the waybar 󰚰 click (2026-10-25) — no unattended switch while work is in progress
    waybarDotfilesUpdateEnable = true; # AINF-505/506: farm-built rev ready for this profile → 󰚰 left of the coffee

    # === Package Modules ===
    systemBasicToolsEnable = true; # Basic system tools (vim, wget, rsync, cryptsetup, etc.)
    systemNetworkToolsEnable = true; # Advanced networking tools (nmap, traceroute, dnsutils, etc.)

    # === Hardware Optimizations ===
    thinkpadEnable = true; # Enable Lenovo Thinkpad hardware optimizations
    thinkpadModel = "lenovo-thinkpad-x13-amd"; # X13 Gen 2 AMD
    thinkfanEnable = true; # Active fan curve: quiet at idle, full speed at 80°C
    thunderboltEnable = false; # X13 AMD has no Thunderbolt
    amdPstateEnable = true; # AMD P-State EPP driver (Zen 3)
    fprintdEnable = true; # Fingerprint reader support
    fwupdEnable = true; # fwupd/LVFS firmware & BIOS updates (fwupdmgr) — needed to fix the ACPI S5 poweroff hang via a BIOS bump past 1.34
    # AINF-282: AMD SMU s2idle resume hang (kernel 6.17→7.x). Cezanne iGPU hung
    # on resume (black screen, LED on, no input, hard-reset only) on 2026-07-11.
    # Disables amdgpu runpm/bapm/aspm so suspend skips the broken SMU path.
    # lactd absent here, so the module's LACT-pause hook is a no-op.
    amdgpuSuspendWorkaround = true;

    # === System Services & Features ===
    sunshineEnable = true; # Enable Sunshine game streaming
    xboxControllerEnable = true; # Enable Xbox controller support (xpadneo)
    prismLauncherEnable = true; # Prism Launcher + AkuCraft instances — connect to AkuCraft over Tailscale

    # === Security Audit Tools ===
    wifiAuditEnable = true; # WiFi security audit toolkit (authorized testing on Actina)

    # === SSH Configuration ===
    sshHostsManaged = true; # Nix-managed ~/.ssh/config (shared SSH host definitions)

    # === Development Tools & AI ===
    developmentToolsEnable = true; # Enable development IDEs and cloud tools
    developmentFullRuntimesEnable = true; # Node.js, Python, Go, Rust on host (needed by npx-based MCP servers and local Node builds)
    githubAccessToken = secrets.githubAccessToken; # GitHub PAT: lifts anon rate limit on flake-input fetches
    jellyseerrApiKey = secrets.jellyseerrApiKey; # Jellyseerr API key for Claude Code MCP (media requests)
    planeApiToken = secrets.planeApiToken; # Plane API token for Claude Code MCP
    # Internal Tailscale vhost, NOT the public host: plane.<publicDomain> sits
    # behind Cloudflare Access, which rejects at the edge before Plane ever sees
    # the API token — the MCP just gets the Access login page as HTML.
    planeApiUrl = "https://plane.${secrets.wildcardLocal}";
    planeWorkspaceSlug = "akuworkspace";
    grafanaMcpToken = secrets.grafanaMcpToken; # Grafana MCP (read-only dashboards + PromQL)
    babybuddyMcpToken = secrets.babybuddyMcpToken or ""; # Baby Buddy MCP as user `claude-akunito` (AINF-565, renamed from `claude` for IRIN-39)
    babybuddyMcpUrl = "https://babybuddy.local.${secrets.publicDomain}";
    grafanaMcpUrl = "https://grafana.local.${secrets.publicDomain}"; # tailnet: the public name sits behind Cloudflare Access since AINF-484 and the MCP got the Access login page
    claudeMcpEnvFromSecrets = true; # AINF-504: MCP creds only in /etc/secrets/claude-mcp.env
    nixRemoteBuildEnable = true; # install.sh / sync-user.sh build on the VPS (scripts/remote-build-preflight.sh)
    # nixTrustAdminUsers = false; # STAGED, after DESK_A passes scripts/tests/nix-untrusted-user-test.sh (run --pre-check here first)
    nixRemoteBuildHostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMMEh6RguJcCpKhMqzfMk7xzv2R06hITIdBxfEk5Crd+";
    # AINF-663: DESK_A (7800X3D, /dev/kvm) for VM tests; per run only, NIX_CONFIG `builders = @/etc/nix/machines-extra`
    # (Daneel workers, public repos) — install.sh/sync-user.sh stay on the VPS alone.
    nixRemoteBuildExtraMachines = [{
      name = "desk-a-builder";
      host = "100.64.0.11";
      port = 22;
      hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIypWbXN/zqRPWWDMLm+Cz++CHW0ebzfheDH2GlDXq9P";
      maxJobs = 2; # audit: 4 nixos-tests with several VMs each push a 30 GB desktop into MemoryHigh while a game runs
      speedFactor = 20; # above the VPS's 10
      features = [ "kvm" "nixos-test" "big-parallel" "benchmark" ];
    }];
    dbClaudeReadonlyConnStr = "postgresql://claude_readonly:${secrets.dbClaudeReadonlyPassword}@vps-prod:5432/plane";
    n8nMcpApiKey = secrets.n8nApiKey; # n8n MCP (workflow automation)
    n8nMcpUrl = "https://n8n.local.${secrets.publicDomain}"; # public hostname is behind Cloudflare Access (AINF-486)
    aichatEnable = false; # Enable aichat CLI tool with OpenRouter support
    nixvimEnabled = false; # Enable NixVim configuration (Cursor IDE-like experience)
    voxtypeEnable = true; # Voxtype voice dictation (hold Hyper+I to speak)

    # === Monitoring ===
    prometheusWorkstationExporterEnable = true; # Lightweight metrics exporter (update timestamps, disk, backup)
    infraNotifyEnable = true; infraNodeName = "x13"; infraBotUrl = "http://100.64.0.6:8765"; # deploy announcements to Infra Alerts (AINF-368)
    claudeSyncEnable = true; # ~/.claude memory/skills/sessions synced with the VPS hub (hooks + 15-min timer + `claude` wrapper)
    claudeCodeTuiFullscreen = true; # drag-select inside Claude copies without wrap breaks
    claudeCodeVoiceEnable = true; # /voice dictation (hold Space) in English: no claudeCodeLanguage on purpose — it also sets the language Claude writes in (AINF-636)
    # Same AI launchers as DESK minus the local GPU (plan docs/akunito/plans/opencode-launchers-x13.md, 2026-11-09).
    nasAiWidgetEnable = true; # Waybar custom/nas-llm + rofi preset switcher (ssh -> `ai preset set` on the NAS)
    openCodeDefaultModel = "";
    openCodeInstructions = [ "~/.claude/CLAUDE.md" "~/.dotfiles/user/app/opencode/instructions.md" ];
    openCodeExternalProviders = [ "deepseek" ]; # key: `opencode-external auth login deepseek` (stored in its DB; the launchers read it from there)
    openCodeExternalDefaultModel = "deepseek/deepseek-flash";
    deepseekLaunchersEnable = true; # opencode-deepseek + claude-deepseek (no sandbox, DeepSeek v4-pro)
    # Infra Alerts bot identity for infra-notify (direct Telegram transport; relay is the fallback)
    grafanaTelegramBotToken = secrets.grafanaTelegramBotToken or "";
    grafanaTelegramChatId = secrets.grafanaTelegramChatId or "";
    infraTelegramDeploysThreadId = secrets.infraTelegramDeploysThreadId or "";

    # === Tailscale Mesh VPN ===
    tailscaleEnable = true; # Enable daemon (but don't auto-connect - manual via Trayscale GUI)
    # trayscaleGuiEnable inherited from LAPTOP-base.nix (true)
    tailscaleLoginServer = "https://${secrets.headscaleDomain}"; # Self-hosted Headscale
    # Roaming: tailscale-lan-toggle sets accept-routes/accept-dns (off at home, on away).
    tailscaleLanAutoToggle = true;
    tailscaleLanRoutedSubnets = [ "192.168.20.0/24" ]; # pfSense advertises it next to 192.168.8.0/24
    tailscaleLanForeignWifiMetric = 50; # docked at home (ethernet 100) with the home WAN dead + wifi on the hotspot: the hotspot takes the default route until the WAN is back
    # Hyper+Shift+Enter → "Boot unlock": SSH into a LUKS-waiting initrd (AINF-514); away from home via the pfSense subnet route
    bootUnlockMenuTargets = [ { label = "NAS (nas-unlock)"; host = "nas-unlock"; } { label = "DESK (desk-unlock)"; host = "desk-unlock"; } ];
    tailscaleAcceptRoutes = false; # initial value only; the toggle owns it
    tailscaleAcceptDns = false; # initial value only; the toggle owns it

    # === Database Client Credentials ===
    # Generate ~/.pgpass, ~/.my.cnf, ~/.redis-credentials for CLI tools and DBeaver
    dbCredentialsEnable = true;
    dbCredentialsHost = "vps-prod"; # VPS Tailscale hostname
    # NOTE: pass the secret ATTRIBUTE NAME, not the value — the value would be
    # baked into a world-readable /nix/store path. Resolved at activation time.
    dbCredentialsPostgres = [
      { database = "plane"; user = "plane"; passwordSecret = "dbPlanePassword"; }
      { database = "rails_database_prod"; user = "liftcraft"; passwordSecret = "dbLiftcraftPassword"; }
    ];
    dbCredentialsMariadb = [
      { database = "nextcloud"; user = "nextcloud"; passwordSecret = "dbNextcloudPassword"; }
    ];
    dbCredentialsRedisPasswordSecret = "redisServerPassword";
  };

  userSettings = base.userSettings // {
    daneelEnable = true; # Claude sessions in the tmux bar + `prefix g`
    # AINF-663: DESK_A's lab account is the second host (system/app/daneel-lab.nix): the poller logs in with its own key, forced
    # to daneel-agent there; a view is this user's own ssh, through the `daneel-lab` alias and its view key (user/app/ssh-hosts.nix).
    # The agent by its path: the lab's shell is sh, which reads no profile for a command. If DESK_A ever drops the poller's key, ssh
    # offers the alias's view key next (IdentityFile adds up): the poller would get a shell there, still without forwarding.
    daneelSettings = {
      self.name = "x13";
      hosts.desk-a-lab = { ssh = "daneel-lab"; agent = "/etc/profiles/per-user/daneellab/bin/daneel-agent"; };
      ssh.identity = "/home/akunito/.ssh/daneel_lab_poller";
    };

    userChromiumEnable = false; # not used any more (2026-10-13)
    username = "akunito";
    name = "akunito";
    email = "owner@example.com";
    dotfilesDir = "/home/akunito/.dotfiles";
    wm = "sway"; # Switched from plasma6 for Sway-only setup (no KDE compilation)
    spotifyUrlHandlerEnable = true; # open.spotify.com links open the Spotify app
    nextcloudUrl = "https://nextcloud.local.akunito.com"; # public host is behind Cloudflare Access, which no native client can pass

    # us(intl) compose override OFF for cross-app consistency (same as DESK):
    # Chromium/Electron ignore ~/.XCompose on Wayland, so terminals/Qt would
    # differ from browsers. Stock dead-key behavior everywhere; ' + space for a
    # literal apostrophe. Flip to true to re-enable the smart "'s" fallback in
    # compose-aware apps only. See user/wm/sway/xcompose.nix and AINF-343.
    usIntlApostropheComposeFix = false;

    # Different theme for YOGAAKU
    theme = "ashes";

    dockerEnable = true;
    # Rootless by default; root daemon only via sudo (AINF-407 R2,
    # docs/akunito/plans/docker-rootless-workstations.md).
    dockerRootlessEnable = true;
    dockerRootRequiresSudo = true;
    virtualizationEnable = false; # REA microVM (AINF-408 F5) will need it; krun only needs /dev/kvm, present already
    qemuGuestAddition = false; # VM

    # Home packages
    homePackages = pkgs: pkgs-unstable: [
      # LAPTOP_X13-specific packages

      # NOTE: vivaldi is provided by user/app/browser/vivaldi.nix module (with KWallet support)
      # NOTE: Development tools in user/app/development/development.nix (controlled by developmentToolsEnable flag)
    ];

    # ============================================================================
    # SOFTWARE & FEATURE FLAGS (USER) - Centralized Control
    # ============================================================================

    # === Package Modules (User) ===
    userBasicPkgsEnable = true; # Basic user packages (browsers, office, communication, etc.)
    userAiPkgsEnable = false; # AI & ML packages (lmstudio, ollama-rocm)
    openCodeEnable = true; # OpenCode + launchers (models in systemSettings: NAS + DeepSeek, no local GPU)
    rangerFullPreviewEnable = true; # Full ranger preview (fonts, ebooks, spreadsheets, etc.)
    testAutomationToolsEnable = true; # AINF-703 diego-notify, realme-check, test-host

    # === Browsers ===
    # Zen alongside Vivaldi (does not claim the http/https handlers), with the
    # sine-web-panels fork for sidebar web panels.
    zenBrowserEnable = true;
    zenSineEnable = true;
    zenTabDiscardEnable = true;
    zenIsDefaultBrowser = true; # Zen owns http/https + the Spotify router; Vivaldi stays installed
    # DESK's profile directory, NAME INCLUDED, because DESK's profile is copied
    # here wholesale (spaces, pinned tabs, extensions, logins). The name is
    # load-bearing twice over: the module adopts nothing unless it matches the
    # directory on disk, and `extensions.json` stores ABSOLUTE paths to every
    # installed .xpi — identical usernames plus an identical directory name are
    # what keep those paths valid across the copy. Renaming it to "default"
    # would leave every extension pointing at a path that does not exist.
    zenProfileDir = "8fl3a3xu.Default (release)";

    # === Gaming & Entertainment ===
    gamesEnable = true; # Master gate for gaming submodules
    gamesLightEnable = true; # Light gaming: RetroArch, emulators, light games, pegasus
    steamPackEnable = true; # Steam gaming platform

    # Different prompt color for LAPTOP
    zshinitContent = ''
      # Keybindings for Home/End/Delete keys
      bindkey '\e[1~' beginning-of-line     # Home key
      bindkey '\e[4~' end-of-line           # End key
      bindkey '\e[3~' delete-char           # Delete key

      PROMPT=" ◉ %U%F{cyan}%n%f%u@%U%F{cyan}%m%f%u:%F{yellow}%~%f
      %F{green}→%f "
      RPROMPT="%F{red}▂%f%F{yellow}▄%f%F{green}▆%f%F{cyan}█%f%F{blue}▆%f%F{magenta}▄%f%F{white}▂%f"
      [ $TERM = "dumb" ] && unsetopt zle && PS1='$ '
    '';
  };
}
