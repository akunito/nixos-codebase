# VPS Base Profile Configuration
# Contains common settings for VPS (Virtual Private Server) profiles
# Analogous to LXC-base-config.nix but for public-facing VPS machines

let
  secrets = import ../secrets/domains.nix;
in
{
  systemSettings = {
    hostname = "vps-nixos";
    profile = "vps";
    gpuType = "none";

    # Disable font injection (no GUI needed)
    fonts = [ ];

    # Kernel modules for VPS (virtio for network in initrd)
    kernelModules = [ ];

    # Security
    fuseAllowOther = true;
    pkiCertificates = [ ];

    # SSH agent sudo: passwordless sudo only via SSH agent forwarding
    # Local/VNC sessions require password (see Phase 1 SEC notes)
    sshAgentSudoEnable = true;
    sshAgentSudoKeys = with import ../lib/agent-sudo-keys.nix; [ desk x13 w11 desk_a ]; # AINF-663
    sshAgentSudoAuthorizedKeysFiles = [ "/etc/ssh/authorized_keys.d/%u" ];
    wheelNeedsPassword = true;
    sudoNOPASSWD = false;

    # Sudo commands — SSH agent provides passwordless sudo via pam_ssh_agent_auth
    sudoCommands = [
      {
        command = "ALL";
        options = [ "SETENV" ];
      }
    ];

    # Network — static IP via systemd-networkd (no DHCP on Netcup)
    networkManager = false;
    useNetworkd = true;
    resolvedEnable = true;
    nameServers = [ "1.1.1.1" "9.9.9.9" ]; # Cloudflare + Quad9 (NOT pfSense)

    # VPS static networking (from encrypted secrets)
    vpsStaticIp = secrets.vpsNetcupIp;
    vpsStaticCidr = "${secrets.vpsNetcupIp}/22";
    vpsGateway = secrets.vpsNetcupGateway;
    vpsSubnetMask = "255.255.252.0";               # /22
    vpsInterface = "ens3";

    # systemd stage 1 (AINF-510, 2026-10-25): LUKS prompt on the Netcup VNC console; emergencyAccess comes with it (lib/flake-base.nix)
    initrdSystemdEnable = true;

    # Firewall — minimal surface for public-facing VPS
    # SSH is VPN-only (accessible via tailscale0 and wg0 trusted interfaces)
    # (2222 initrd SSH removed 2026-10-25, AINF-510: LUKS is unlocked on the Netcup VNC console)
    # 41641: Tailscale direct connections
    # 51820: WireGuard backup tunnel
    allowedTCPPorts = [ ];
    allowedUDPPorts = [
      3478  # DERP STUN relay (Tailscale NAT traversal)
      41641 # Tailscale direct connections
      51820 # WireGuard backup tunnel
    ];

    # SSH
    sshPort = 56777; # VPN-only SSH (Tailscale/WireGuard trusted interfaces)
    sshVpnOnly = true; # Don't open SSH port in public firewall (VPN trusted interfaces only)
    sshHardenEnable = true; # SEC-SSH-001/002: strict timeouts, ciphers, auth limits

    # SSH keys (same as LXC base)
    authorizedKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB4U8/5LIOEY8OtJhIej2dqWvBQeYXIqVQc6/wD/aAon owner@example.com" # Desktop
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAwUXqQXLaKW/WjsZ95fjHKU7sIhNEeqW685TbsrePiK owner@example.com" # Laptop (X13)
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIkhQOHvPAXzA41MYcRBC6Vnv15FDgaFljWVrXoSwk1t akunito@DESK_W11" # DESK_W11 (NixOS-WSL on the DESK box)
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJry3ebbc9eblqUUk/vpoguEtCgapOCO4z98wGuoQSEb akunito@nixosagadesk" # DESK_A akunito (passphrase; AINF-608)
    ];

    # Prometheus Exporters (enabled by default for monitoring)
    prometheusExporterEnable = true;
    prometheusExporterCadvisorEnable = true;

    # Egress monitoring (SEC-AUDIT-04: visibility from day one)
    egressAuditEnable = true;

    # NFS client (disabled on VPS)
    nfsClientEnable = false;
    nfsMounts = [ ];

    # System packages (similar to LXC base but with VPS additions)
    systemPackages =
      pkgs: pkgs-unstable: with pkgs; [
        vim
        wget
        zsh
        git
        git-crypt
        rclone
        btop
        fzf
        tldr
        home-manager
        jq
        python3
        pkgs-unstable.uv
        iproute2
        openssl
        traceroute
        restic
        rsync
      ];

    # Swap file (VPS has real disk, enable swap as safety net)
    swapFileEnable = true;
    swapFileSyzeGB = 4;

    systemStable = true; # VPS uses stable for production servers

    # Fail2ban (public-facing VPS needs this)
    fail2banEnable = true;
    # AINF-471: direct public traffic is only nginx 80/443 (headscale.akunito.com, DNS-only, plus the default
    # server); Cloudflare-proxied hosts arrive through cloudflared on 127.0.0.1, so no Cloudflare edge IP
    # reaches nginx and none can be banned. Tunnel abusers show as 127.0.0.1 and are out of fail2ban's reach.
    fail2banNginxAccessLogJails = true;
    # recidive off (Opus audit 2026-10-26): 3 bans/1d is unreachable when every ban lasts ≥ 24 h on the same
    # ports (Total banned 0 since 10-22); bantime-increment overalljails already escalates repeaters to 1 week.
    fail2banRecidiveEnable = false;
    # own public IP (tailscaled/containers hairpin through nginx). The nginx jails front the Headscale control
    # plane + DERP, and 3 scanner-pattern 404s from any device behind the home NAT banned the whole house for 24 h
    # on 2026-10-23. Home WAN IP is dynamic (Orange PL; the /32 went stale 2026-10-24) → ignored through pfSense's
    # wg0 endpoint instead of a fixed entry.
    fail2banExtraIgnoreIP = [ "${secrets.vpsNetcupIp}/32" ];
    fail2banIgnoreWgPeerEndpoint = { interface = "wg0"; allowedIp = "172.26.5.1/32"; };
    firewallLogRefusedConnections = false; # ~20k kernel lines/day, no consumer (no promtail/alloy/loki on the host)

    # Journald limits (more generous than LXC - VPS has 1TB disk)
    # AINF-467: 2G held only ~16 d at 64-192 MB/day. With this patch ~80 MB/day (estimate: ~6k lines/h × 550 B);
    # 30 d ≈ 2.4 G, 5G leaves room for deploy days and for the offline-peer tailscaled spam until AINF-463/472.
    journaldMaxUse = "5G";
    journaldMaxRetentionSec = "30day";
    journaldMaxFileSec = "1day"; # daily files, so the 30-day vacuum drops one day at a time
    journaldKeepFree = "50G";    # 1 TB root shared with docker/postgres/restic cache; journald yields first
    dockerImageReapCacheDays = 0;        # AINF-474: the 7-day filter freed 10 MB of a 21 GB cache
    dockerImageReapCacheMax = "5GB";
    dockerImageReapAnonVolumeDays = 30;   # AINF-474: 94 empty anonymous volumes (4-20 KB, piled up since 2026-02) removed by hand 2026-10-23; the reaper keeps them from coming back
    coredumpMaxUse = "1G"; # AINF-464: 2.4 GB of Immich cores in 2 weeks (tmpfiles ages them out at 2w)
    bootEspPrivate = true; # AINF-473: generated hardware-configuration carries fmask=0022 → random-seed world-readable

    # Server environment
    serverEnv = "PROD";

    # Database bind address. Rootless containers reach the host on 10.0.2.2, which arrives as
    # 127.0.0.1 (host loopback enabled), so 0.0.0.0 is not needed for them; VPS_PROD narrows it
    # with databaseListenAddresses (AINF-470).
    databaseBindAddress = "0.0.0.0";
    databaseFirewallOpen = false; # Don't open database ports in public firewall

    # ACME — no Proxmox shared mount on VPS
    acmeCopyToSharedCerts = false;

    # Auto-updates — manual only for VPS (too critical for auto-update)
    autoSystemUpdateEnable = false;
    autoUserUpdateEnable = false;

    # GitHub access token for nix flake fetches
    githubAccessToken = secrets.githubAccessToken;

    systemStateVersion = "25.11";
  };

  userSettings = {
    username = "akunito";
    name = "akunito";
    email = "owner@example.com";
    dotfilesDir = "/home/akunito/.dotfiles";
    extraGroups = [
      "wheel"
    ];

    theme = "io";
    wm = "none"; # Server profile

    # Override terminal/font settings (no GUI needed)
    term = "bash";
    font = "";

    gitUser = "akunito";
    gitEmail = "owner@example.com";

    dockerEnable = false; # Root docker disabled; rootless docker configured in vps/base.nix
    dockerRootlessEnable = true; # Rootless Docker for VPS security
    virtualizationEnable = false;
    qemuGuestAddition = false;

    # Home packages
    # git-crypt: use pkgs-unstable to share store path with the unstable
    # version pulled in by user/packages/user-basic-pkgs.nix +
    # user/app/claude-code/claude-code.nix + user/app/development/development.nix
    # (normalised in commit 991f714). On stable-system profiles, pkgs.git-crypt
    # and pkgs-unstable.git-crypt resolve to different store paths and
    # collide in HM's buildEnv.
    # claude-code comes from user/app/claude-code/claude-code.nix (claudeCodeEnable, standalone mode), which
    # ships the patched derivation from claude-sync-pkg.nix; listing pkgs-unstable.claude-code here too made
    # HM's buildEnv fail on bin/claude (2026-10-22, AINF-447).
    homePackages = pkgs: pkgs-unstable: [
      pkgs.zsh
      pkgs.git
      pkgs-unstable.git-crypt
    ];

    # === Shell Customization ===
    starshipHostStyle = "bold #FF4500"; # Orange-Red for VPS (public-facing, high visibility)

    zshinitContent = ''
      # Keybindings for Home/End/Delete keys
      bindkey '\e[1~' beginning-of-line     # Home key
      bindkey '\e[4~' end-of-line           # End key
      bindkey '\e[3~' delete-char           # Delete key

      # Ensure proper terminal type for colors and cursor visibility
      export TERM=''${TERM:-xterm-256color}
      export COLORTERM=truecolor

      # Explicitly set HOST for zsh %m expansion
      export HOST=$(hostname)

      PROMPT=" ◉ %U%F{red}%n%f%u@%U%F{#FF4500}%m%f%u:%F{yellow}%~%f
      %F{green}→%f "
      RPROMPT="%F{red}▂%f%F{yellow}▄%f%F{green}▆%f%F{cyan}█%f%F{blue}▆%f%F{magenta}▄%f%F{white}▂%f"
      [ $TERM = "dumb" ] && unsetopt zle && PS1='$ '
    '';

    sshExtraConfig = ''
      # sshd.nix -> programs.ssh.extraConfig
      Host github.com
        HostName github.com
        User akunito
        IdentityFile ~/.ssh/id_ed25519
        AddKeysToAgent yes
    '';

    # === Package Modules (User) - ALL DISABLED (Headless Server) ===
    userBasicPkgsEnable = false;
    userAiPkgsEnable = false;
  };
}
