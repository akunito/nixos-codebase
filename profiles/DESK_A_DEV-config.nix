# DESK_A_DEV — unattended dev/test box for winsub (hostname: nixosakudev)
#
# Derived from DESK-config.nix (Diego's Sway rig: the same compositor stack the
# winsub work targets) and TRIMMED: no homelab services, no backups, no media/AI
# desktop extras, no games. It lives on its own drive + ESP in the DESK_A box
# (Aga's Plasma install and an optional Windows stay on their own drives).
#
# SECRETS-FREE BY CONSTRUCTION: git-crypt stays LOCKED on this box. DESK-config's
# `withoutPrivate` never reads secrets/domains.nix: its `secrets` is a throw, so
# every attribute DESK-config derives from `secrets.*` is overridden here
# ("secret-derived attributes" below); one that is used and not overridden fails
# every eval of this profile (unused ones are never forced).
# DESK's private part (profiles/DESK-private.nix, git-crypt since AINF-644 P2) is NOT imported: `withoutPrivate` below.
# Its settings are DESK-only; this box gets the public defaults for them. Guard: scripts/tests/desk-a-dev-locked-eval.sh.
#
# Hardware: AMD Ryzen 7 7800X3D + Radeon RX 9060 XT (Navi 44, RDNA4), amdgpu.
# Driven over SSH (Tailscale) from DESK; keyboard/mouse by a Pico 2 H, screen by
# the Elgato 4K X on DESK; watchdog + BootNext hand-off via system/hardware/devbox.nix.

let
  base = (import ./DESK-config.nix).withoutPrivate; # never DESK's private part: ciphertext on this locked box
  headscaleDomain = "headscale.akunito.com"; # public — no git-crypt needed here
in
{
  useRustOverlay = false;

  systemSettings = base.systemSettings // {
    # ---- identity -----------------------------------------------------------
    hostname = "nixosakudev"; # must differ from nixosagadesk (Headscale node name)
    giteaClientEnable = true; # AINF-505: Gitea host keys in known_hosts (origin = Gitea)
    envProfile = "DESK_A_DEV";
    agentSudoEnable = false; # AINF-717: DESK's NOPASSWD deploy helper + allowlist stay on DESK
    win11VmctlEnable = false; # AINF-717: DESK's win11 guest wrapper
    gameIsolationEnable = false; # AINF-709 games user + sandbox is DESK's (its game map and NTFS volumes)
    installCommand = "$HOME/.dotfiles/install.sh $HOME/.dotfiles DESK_A_DEV -s -u";

    # ---- hardware (DESK_A box) ---------------------------------------------
    gpuType = "amd";
    amdLACTdriverEnable = false;          # no fan/OC control needed on the dev box
    amdgpuSuspendWorkaround = true;        # RDNA4 SMU suspend regression
    amdgpuDisableIps = false;              # DESK-specific DMCUB issue, not reproduced here
    amdgpuStackPinEnable = true;           # AINF-616: same pinned kernel + firmware as DESK_A (same RDNA4 box); explicit, DESK sets it too
    gpuMemSamplerEnable = false;
    vramSamplerEnable = false;
    kernelModules = [ ];                   # no controllers on the dev box
    btrfsAutoScrubEnable = false;          # filesystem chosen at install time
    hibernateEnable = false;
    joycondEnable = false;
    xboxControllerEnable = false;
    webcamControlsEnable = false;
    rgbOffOpenrgbArgs = [ ];
    rgbOffUsbDevices = [ ];
    pkiCertificates = [ ];               # DESK-only local CA files

    # ---- unattended dev box (system/hardware/devbox.nix) --------------------
    devBoxEnable = true;
    devBoxAutoLoginUser = "akunito";      # greetd -> Sway without a password
    devBoxEspPartUuid = null;              # set after install: PARTUUID of this drive's ESP (enables `sudo devbox-reboot`)
    devBoxBootOrderFirst = false;          # Aga's DESK_A entry stays first: power-on/power loss/watchdog land in her OS; this OS only by BootNext
    greetdEnable = true;
    sddmEnable = false;
    sudoAskpassEnable = false;             # nobody at the keyboard
    sudoTimestampTimeoutMinutes = 180;
    sshAgentSudoEnable = true;             # passwordless sudo over `ssh -A` (install.sh from DESK)
    sshAgentSudoKeys = with import ../lib/agent-sudo-keys.nix; [ desk x13 ]; # AINF-663: as authorizedKeys below
    authorizedKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB4U8/5LIOEY8OtJhIej2dqWvBQeYXIqVQc6/wD/aAon owner@example.com" # Desktop
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAwUXqQXLaKW/WjsZ95fjHKU7sIhNEeqW685TbsrePiK owner@example.com" # Laptop (X13)
    ];

    # ---- network: single NIC, pfSense reservation by MAC (same MAC as DESK_A) -
    networkBondingEnable = false;
    networkBondingVlans = [ ];
    ipAddress = "192.168.8.79";
    wifiIpAddress = "192.168.8.79";
    wifiPowerSave = false;
    nameServers = [ "192.168.8.1" "192.168.8.1" ];
    resolvedEnable = false;
    wolEnable = false;                     # enable once the NIC name is known (needs Ethernet)
    wireguardEnable = false;
    tailscaleEnable = true;
    trayscaleGuiEnable = true;
    tailscaleLoginServer = "https://${headscaleDomain}";
    tailscaleAcceptRoutes = false;
    tailscaleAcceptDns = false;
    tailscaleLanAutoToggle = false;        # DESK's hotspot toggle (2026-11-12) stays off here: the prefs above are asserted at boot as before

    # ---- homelab / services: OFF ------------------------------------------
    nextcloudEnable = false;
    goaCalendarEnable = false;
    claudeBackupToNextcloudEnable = false;
    nixBinaryCacheServeEnable = false;
    homeBackupEnable = false;
    nfsBackupEnable = false;
    nfsServerEnable = false;
    nfsClientEnable = false;
    ollamaServerEnable = false;
    llamaServerEnable = false;
    dockerRootlessKrunEnable = false;
    reaSandboxEnable = false;
    sunshineEnable = false;
    prismLauncherEnable = false;
    prometheusWorkstationExporterEnable = false;
    claudeSyncEnable = false;              # Claude drives this box from DESK; no memory sync here
    claudeBrowserEnable = false;           # brave-claude (AINF-646) is DESK's
    nasAiWidgetEnable = false;
    lmstudioEnabled = false;
    voxtypeEnable = false;
    dbCredentialsEnable = false;
    dbCredentialsPostgres = [ ];
    infraNotifyEnable = true;              # relay mode (secrets-free), like DESK_A
    infraNodeName = "desk-a-dev";
    infraBotUrl = "http://100.64.0.6:8765";
    developmentToolsEnable = true;
    gamemodeEnable = false;
    nolvusEnable = false; # Nolvus tooling is DESK-only

    # ---- secret-derived attributes of DESK-config: every one overridden ------
    githubAccessToken = "";
    jellyseerrApiKey = "";
    planeApiToken = "";
    planeApiUrl = "";
    grafanaMcpToken = "";
    grafanaMcpUrl = "";
    babybuddyMcpToken = "";
    babybuddyMcpUrl = "";
    dbClaudeReadonlyConnStr = "";
    n8nMcpApiKey = "";
    n8nMcpUrl = "";
    grafanaTelegramBotToken = "";
    grafanaTelegramChatId = "";
    infraTelegramDeploysThreadId = "";
  };

  userSettings = base.userSettings // {
    testAutomationToolsEnable = false;     # AINF-703: DESK turns it on; diego-notify/realme-check/test-host assume TA_SELF=DESK and the Realme on its USB
    dockerRootlessEnable = true;           # rootless docker stays (builds in docker run --rm)
    virtualizationEnable = true;           # virt-manager/virtiofsd/virtio-win; QEMU itself comes from winsub's flake
    spotifyUrlHandlerEnable = false;
    userAiPkgsEnable = false;
    openCodeEnable = false;
    userMediaRecordingEnable = false;
    userGamedevPkgsEnable = false;
    zenBrowserEnable = false;
    zenSineEnable = false;
    zenIsDefaultBrowser = false;
    gamesEnable = false;
    gamesLightEnable = false;
    protongamesEnable = false;
    starcitizenEnable = false;
    GOGlauncherEnable = false;
    steamPackEnable = false;
    vkbasaltEnable = false;
    dolphinEmulatorPrimehackEnable = false;
    rpcs3Enable = false;
  };
}
