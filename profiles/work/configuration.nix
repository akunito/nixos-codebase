# Edit this configuration file to define what should be installed on
# your system.  Help is available in the configuration.nix(5) man page
# and in the NixOS manual (accessible by running ‘nixos-help’).

{
  pkgs,
  pkgs-unstable,
  lib,
  systemSettings,
  userSettings,
  inputs,
  ...
}:

{
  imports = [
    ../../system/hardware-configuration.nix
    ../../system/shell/env-profile.nix
    ../../system/hardware/systemd.nix # systemd config / journald parameters (logs)
    ../../system/hardware/kernel.nix # Kernel config using xanmod
    ../../system/hardware/power.nix # Power management
    ../../system/hardware/time.nix # Network time sync
    ../../system/hardware/opengl.nix # package for AMD opengl
    ../../system/hardware/gpu-monitoring.nix # GPU monitoring tools
    ../../system/hardware/printing.nix # Printer
    ../../system/hardware/bluetooth.nix # Bluetooth config
    ../../system/hardware/performance.nix # Performance optimizations (desktop-only)
    ../../system/hardware/io-scheduler.nix # I/O scheduler optimization (desktop-only)
    (./. + "../../../system/wm" + ("/" + userSettings.wm) + ".nix") # My window manager
    ../../system/app/portals.nix # XDG Desktop Portal (KDE file picker)
    ../../system/app/online-accounts.nix # GNOME Online Accounts + Evolution Data Server (gated by goaCalendarEnable)
    ../../system/app/virtualization.nix # qemu, virt-manager, distrobox
    (import ../../system/app/docker.nix {
      storageDriver = null;
      # Workstations run dev stacks whose compose files publish on 0.0.0.0.
      # Disabling the userland proxy makes DOCKER-USER the single enforcement
      # point for those ports (see system/security/docker-firewall.nix).
      userlandProxy = !(systemSettings.dockerFirewallEnable or false);
      inherit pkgs pkgs-unstable userSettings lib;
    })
    ../../system/app/docker-rootless-workstation.nix # rootless daemon as default (self-gates on dockerRootlessEnable; AINF-407)
    ../../system/app/docker-rootless-maintenance.nix # GC-proof daemon ns, docker-prune, user-manager reload (self-gates on dockerRootlessEnable)
    ../../system/app/rea-cases-mount.nix # noexec ~/rea/cases for the REA sandbox (self-gates on reaSandboxEnable; AINF-408)
    ../../system/security/sudo.nix # Doas instead of sudo
    ../../system/security/gpg.nix # GnuPG (ssh/key agent)
    ../../system/security/blocklist.nix # Blocklist for hosts
    # ../../system/security/fail2ban.nix # Fail2ban config to be set up
    ../../system/security/firewall.nix # Firewall setup
    ../../system/security/firejail.nix
    # ../../system/security/openvpn.nix # Not configured yet
    ../../system/security/automount.nix
    ../../system/security/restic.nix # Manage backups
    ../../system/security/polkit.nix # Security rules
    ../../system/security/secret-files.nix # homelab.secretFiles → /etc/secrets rendered by install.sh, never in the store (AINF-503)
    ../../system/app/claude-mcp-env.nix # /etc/secrets/claude-mcp.env for Claude Code MCP (AINF-504)
    ../../system/security/gitea-client.nix # Gitea host keys pinned for the deploy chain (AINF-505, flag giteaClientEnable)
    ../../system/security/store-source-sweep.nix # delete decrypted repo copies from /nix/store (flag nixStoreSourceSweepEnable)
    ../../system/security/auto-deploy.nix # node deploys origin/main after the farm built it (flag autoSystemDeployEnable, AINF-505)
    ../../system/security/fscrypt-home.nix # encrypted homes unlocked at login (flag fscryptEnable, extraLoginUsers.*.encryptedHome; AINF-628)
    ../../system/security/nix-access-token.nix # GitHub PAT -> 0600 per-user nix.conf (keeps it out of the world-readable store)
    ../../system/app/nix-binary-cache.nix # Local binary cache server (self-gates on nixBinaryCacheServeEnable)
    ../../system/app/nix-binary-cache-client.nix # Consume a local binary cache (self-gates on nixBinaryCacheSubstituters)
    ../../system/app/secnews-inventory.nix # security news pipeline: read-only inventory + run lock (flag secnewsInventoryEnable, AINF-533)
    ../../system/app/secnews-pipeline.nix # security news pipeline runner: DESK/X13 user timer, VPS AI-free fallback (AINF-533)
    ../../system/app/nix-remote-build.nix # build on the VPS while developing (self-gates on nixRemoteBuildEnable)
    ../../system/app/nix-build-serve.nix # remote builder for dev machines, DESK_A for X13 (self-gates on nixBuildServeEnable, AINF-663)
    ../../system/app/lock-rollout.nix # `lock-rollout` CLI, forced flake.lock rollout DESK → NAS → VPS (flag lockRolloutEnable, AINF-637)
    ../../system/app/daneel-lab.nix # Daneel's lab account, a second host for its runs (flag daneelLabEnable, AINF-663)
    ../../system/security/docker-firewall.nix # DOCKER-USER backstop: published container ports otherwise bypass the firewall
    (import ../../system/security/sshd.nix {
      authorizedKeys = systemSettings.authorizedKeys; # SSH keys
      inherit userSettings;
      inherit systemSettings;
      inherit lib;
    })
    ../../system/security/autoupgrade.nix # auto upgrade
    # Patches
    #../../patches/pcloudfixes.nix # pcloud fix https://gist.github.com/zarelit/c71518fe1272703788d3b5f570ef12e9

  ]
  ++ lib.optional systemSettings.stylixEnable ../../system/style/stylix.nix # Stylix theme
  ++ lib.optional (userSettings.flatpakEnable or true) ../../system/app/flatpak.nix # services.flatpak (AINF-446 flag, same as the HM side)
  ++ lib.optional systemSettings.sambaEnable ../../system/app/samba.nix # Samba config
  ++ lib.optional systemSettings.xboxControllerEnable ../../system/hardware/xbox.nix # Xbox wireless controller
  ++ lib.optional systemSettings.joycondEnable ../../system/hardware/joycond.nix # Joy-Con controller support
  ++ lib.optional systemSettings.appImageEnable ../../system/app/appimage.nix # AppImage support
  ++ lib.optional (systemSettings.zswapEnable or false) ../../system/hardware/zswap.nix # zswap in front of the disk swap, swappiness 100; excludes zram (AINF-548)
  ++ lib.optional (systemSettings.maintenanceResumeGuardEnable or false) ../../system/hardware/maintenance-resume-guard.nix # heavy maintenance waits for a quiet desktop after resume/boot (AINF-548)
  ++ lib.optional (systemSettings.nixLdEnable or false) ../../system/app/nix-ld.nix # run pre-built FHS binaries (VS Code extensions bundle their own)
  ++ lib.optional systemSettings.starCitizenModules ../../system/app/starcitizen.nix # Star Citizen support
  ++ lib.optional systemSettings.mount2ndDrives ../../system/hardware/drives.nix # Mount drives
  ++ lib.optional (systemSettings.enableSwayForDESK == true) ../../system/wm/sway.nix # SwayFX (if enabled for DESK profile)
  ++ lib.optional systemSettings.thinkpadEnable ../../system/hardware/thinkpad.nix # Lenovo Thinkpad hardware optimizations
  ++ lib.optional (systemSettings.thunderboltEnable or false) ../../system/hardware/thunderbolt.nix # Thunderbolt dock/device support
  ++ lib.optional (systemSettings.suspendDebugEnable or false) ../../system/hardware/suspend-debug.nix # Suspend/resume instrumentation
  ++ lib.optional ((systemSettings.amdgpuSuspendWorkaround or false) || (systemSettings.amdgpuDisableIps or false)) ../../system/hardware/amdgpu-suspend-workaround.nix # AINF-282 SMU mitigation + DMCUB/IPS resume mitigation (independent flags)
  ++ lib.optional (systemSettings.gpuMemSamplerEnable or false) ../../system/hardware/gpu-mem-sampler.nix # Journal VRAM/GTT/MemAvailable — watches for the suspend GTT ratchet regressing
  ++ lib.optional (systemSettings.tailscaleEnable or false) ../../system/app/tailscale.nix # Tailscale mesh VPN
  ++ lib.optional (systemSettings.hibernateEnable or false) ../../system/hardware/hibernate.nix # Hibernation with LUKS-encrypted swap (self-gates on hibernateSwapLuksUUID; warns when half-configured)
  ++ lib.optional (systemSettings.laptopPowerTuningEnable or false) ../../system/hardware/laptop-power-tuning.nix # Laptop idle power reduction
  ++ lib.optional (systemSettings.autoSuspendInhibit or false) ../../system/hardware/inhibit-auto-suspend.nix # Block idle auto-suspend on always-on desktops (Plasma/PowerDevil)
  ++ lib.optional (systemSettings.greeterLidSuspendEnable or false) ../../system/hardware/greeter-lid-suspend.nix # Suspend on lid close at the login screen (Plasma laptops with logind lid=ignore)
  ++ lib.optional (systemSettings.fprintdEnable or false) ../../system/hardware/fingerprint.nix # Fingerprint reader support
  ++ lib.optional (systemSettings.lidWakeResleepEnable or false) ../../system/hardware/lid-wake-resleep.nix # Re-suspend after a lid-close wake
  ++ lib.optional ((systemSettings.amdPmcSmiQuirkProduct or null) != null) ../../system/hardware/amd-pmc-smi-quirk.nix # amd_pmc with one more fwbug_list entry
  ++ lib.optional (systemSettings.amdgpuStackPinEnable or false) ../../system/hardware/amdgpu-stack-pin.nix # AINF-616 kernel + linux-firmware pinned (nixpkgs-amdgpu), Mesa series gated
  ++ lib.optional (systemSettings.fwupdEnable or false) ../../system/hardware/fwupd.nix; # fwupd/LVFS firmware & BIOS updates

  # Ensure nix flakes are enabled
  nix.package = pkgs.nixVersions.stable;
  # NOTE: access-tokens is deliberately NOT set here. /etc/nix/nix.conf is a
  # world-readable store file, so interpolating the PAT into it exposes it to
  # every local user/process. The token is written at activation time to
  # per-user nix.conf files with mode 0600 instead — see
  # system/security/nix-access-token.nix (imported below).
  nix.extraOptions = ''
    experimental-features = nix-command flakes
  '';

  # Set nix path to use flake inputs (not channels) - suppresses warning about missing channels
  nix.nixPath = [ "nixpkgs=flake:nixpkgs" ];

  # Automatic garbage collection + store dedup.
  # The server-side profiles (homelab, vps, proxmox-lxc) have always had this;
  # the workstation profiles never did, so /nix/store grew unbounded (209 GB on
  # DESK with only 8 system generations — the rest was old user/dev closures).
  # Workstations churn a lot more than servers, so keep a longer retention.
  nix.gc = {
    automatic = lib.mkDefault (systemSettings.nixGcAutomatic or true);
    dates = lib.mkDefault (systemSettings.nixGcDates or "weekly");
    options = lib.mkDefault (systemSettings.nixGcOptions or "--delete-older-than 30d");
  };
  # Hard-link identical files in the store. Cheaper than auto-optimise-store
  # (which slows down every single build) since it runs on a timer instead.
  nix.optimise = {
    automatic = lib.mkDefault true;
    dates = lib.mkDefault [ "weekly" ];
  };

  # Same as profiles/vps/base.nix (AINF-473). mkForce: the generated [ "fmask=0022" "dmask=0022" ] would
  # otherwise be concatenated. Only for a vfat ESP: LAPTOP_YOGA's /boot is ext4 inside LUKS (BIOS GRUB) and
  # would fail to mount with fmask — so this is per profile (X13), not LAPTOP-base. Applies from next boot.
  fileSystems = lib.mkIf systemSettings.bootEspPrivate {
    ${systemSettings.bootMountPath}.options = lib.mkForce [ "fmask=0077" "dmask=0077" ];
  };

  # Btrfs scrub: verifies every checksum on the LUKS-backed / and /home volumes.
  # Neither had ever been scrubbed ("no stats available"). These are
  # single-device volumes so a scrub can only DETECT bitrot, not repair it — but
  # silent detection beats discovering it from a corrupt restore.
  services.btrfs.autoScrub = lib.mkIf (systemSettings.btrfsAutoScrubEnable or false) {
    enable = true;
    interval = systemSettings.btrfsAutoScrubInterval or "monthly";
    fileSystems = systemSettings.btrfsAutoScrubFileSystems or [ "/" ];
  };
  # On unstable (nixos-26.05+) we override the registry to point at our flake's
  # nixpkgs input. On nixos-25.11 (stable), nix-flakes.nix and nixpkgs-flake.nix
  # both set this path and conflict — we let the NixOS-module auto-config win
  # there (same pattern as profiles/homelab/base.nix and proxmox-lxc/base.nix).
  nix.registry = lib.mkIf (!(systemSettings.systemStable or false)) {
    nixpkgs.flake = lib.mkForce inputs.nixpkgs;
  };
  nixpkgs.overlays = [
    (final: prev: {
      logseq = prev.logseq.overrideAttrs (oldAttrs: {
        postFixup = ''
          makeWrapper ${prev.electron_27}/bin/electron $out/bin/${oldAttrs.pname} \
            --set "LOCAL_GIT_DIRECTORY" ${prev.git} \
            --add-flags $out/share/${oldAttrs.pname}/resources/app \
            --add-flags "\''${NIXOS_OZONE_WL:+\''${WAYLAND_DISPLAY:+--ozone-platform-hint=auto --enable-features=WaylandWindowDecorations}}" \
            --prefix LD_LIBRARY_PATH : "${prev.lib.makeLibraryPath [ prev.stdenv.cc.cc.lib ]}"
        '';
      });
    })
  ];

  # logseq
  nixpkgs.config.permittedInsecurePackages = [
    "electron-27.3.11"
  ];

  # wheel trusted by nix-daemon unless nixTrustAdminUsers = false (lib/defaults.nix); then NixOS's own [ "root" ] stays.
  nix.settings.trusted-users = lib.mkIf (systemSettings.nixTrustAdminUsers or true) [ "@wheel" ];

  # Allow unfree packages
  nixpkgs.config.allowUnfree = true;

  # Kernel modules
  boot.kernelModules = systemSettings.kernelModules;

  # Bootloader
  # Use systemd-boot if uefi, default to grub otherwise
  boot.loader.systemd-boot.enable = if (systemSettings.bootMode == "uefi") then true else false;
  boot.loader.efi.canTouchEfiVariables = if (systemSettings.bootMode == "uefi") then true else false;
  boot.loader.efi.efiSysMountPoint = systemSettings.bootMountPath; # does nothing if running bios rather than uefi
  boot.loader.grub.enable = if (systemSettings.bootMode == "uefi") then false else true;
  boot.loader.timeout = systemSettings.bootLoaderTimeout or 5;
  # A single stray process must not hold the whole shutdown for 90 s (user units; the system side measured 0.65 s).
  systemd.user.settings.Manager.DefaultTimeoutStopSec = systemSettings.userManagerStopTimeout or "90s"; # 26.11: systemd.user.extraConfig removed
  # The user manager itself (upstream 120 s, and it goes through two phases when a process is unkillable).
  # extraLoginUsers.*.umask (AINF-609): instance drop-in user@<uid>.service.d, so the user manager and everything the
  # session starts (Plasma, user units) inherit it; /etc/login.defs UMASK does not reach the manager (measured 0022 on DESK_A).
  systemd.services = lib.mkMerge ([
    { "user@".serviceConfig.TimeoutStopSec = systemSettings.userManagerServiceStopTimeout or "120s"; }
  ] ++ map (u: {
    # restartIfChanged = false like NixOS's user@ template: a deploy must not restart (= log out) a running session; the
    # umask applies from the user's next login
    "user@${toString u.uid}" = { overrideStrategy = "asDropin"; restartIfChanged = false; serviceConfig.UMask = u.umask; };
  }) (builtins.filter (u: (u.umask or null) != null) (systemSettings.extraLoginUsers or [ ])));
  boot.loader.grub.device = systemSettings.grubDevice; # does nothing if running uefi rather than bios
  boot.loader.grub.enableCryptodisk = systemSettings.grubEnableCryptodisk; # Enable cryptodisk for encrypted /boot (LUKS)

  # Networking
  networking.hostName = systemSettings.hostname; # Define your hostname on flake.nix
  networking.networkmanager.enable = systemSettings.networkManager; # Use networkmanager
  networking.networkmanager.dns = "default"; # DNS
  # networking.networkmanager.wifi.powersave = systemSettings.wifiPowerSave; # Enable wifi powersave
  # Country for the wifi card (systemSettings.wifiRegulatoryDomain): a user regulatory hint each time a wifi phy
  # appears. MT7922 cards are self-managed and some start in "00" = 2.4 GHz only: DESK_A after a cold boot
  # 2026-11-23 had every 5 GHz channel disabled and no 5 GHz network in scans; `iw reg set PL` brought them
  # back at once (connecting to an AP that advertises its country did not). DESK's Foxconn module boots in PL.
  services.udev.extraRules = lib.mkIf ((systemSettings.wifiRegulatoryDomain or "") != "") ''
    ACTION=="add", SUBSYSTEM=="ieee80211", RUN+="${pkgs.iw}/bin/iw reg set ${systemSettings.wifiRegulatoryDomain}"
  '';
  # networking.defaultGateway = lib.mkIf (systemSettings.defaultGateway != null) systemSettings.defaultGateway; # Define your default gateway
  # networking.nameservers = systemSettings.nameServers; # Define your DNS servers
  # Wireguard
  networking.wireguard.enable = systemSettings.wireguardEnable;
  # DNS resolved ?
  services.resolved.enable = systemSettings.resolvedEnable;

  # Timezone and locale
  time.timeZone = systemSettings.timezone; # time zone
  i18n.defaultLocale = systemSettings.locale;
  i18n.extraLocaleSettings = {
    LC_ADDRESS = systemSettings.locale;
    LC_IDENTIFICATION = systemSettings.locale;
    LC_MEASUREMENT = systemSettings.locale;
    LC_MONETARY = systemSettings.locale;
    LC_NAME = systemSettings.locale;
    LC_NUMERIC = systemSettings.locale;
    LC_PAPER = systemSettings.locale;
    LC_TELEPHONE = systemSettings.locale;
    LC_TIME = systemSettings.timeLocale; # Use timeLocale for Monday as first day of week
  };

  # User account
  assertions = [{
    assertion = !(systemSettings.homeManagerOnly or false);
    message = "profile ${systemSettings.envProfile or "?"} is homeManagerOnly: deploy the machine's own profile, use only its homeConfiguration";
  }] ++ map (u: {
    assertion = (u.umask or null) == null || (u.uid or null) != null;
    message = "extraLoginUsers ${u.name}: umask needs uid (the drop-in goes on user@<uid>.service)";
  }) (systemSettings.extraLoginUsers or [ ]) ++ [
    {
      assertion = (systemSettings.swapRandomEncryptionDevice or null) == null
        || lib.hasPrefix "/dev/disk/by-partuuid/" systemSettings.swapRandomEncryptionDevice
        || lib.hasPrefix "/dev/disk/by-id/" systemSettings.swapRandomEncryptionDevice;
      message = "swapRandomEncryptionDevice must be /dev/disk/by-partuuid/… (or by-id): by-uuid/by-label vanish after the first boot, the swap signature is rewritten inside the mapping";
    }
    {
      assertion = (systemSettings.swapRandomEncryptionDevice or null) == null
        || !((systemSettings.hibernateEnable or false) || systemSettings.swapFileEnable);
      message = "swapRandomEncryptionDevice replaces every swapDevices entry (mkForce): incompatible with hibernateEnable (new key each boot, no resume) and swapFileEnable";
    }
  ];

  users.users = lib.mkMerge [
    {
      ${userSettings.username} = {
        isNormalUser = true;
        description = userSettings.name;
        extraGroups = userSettings.extraGroups;
        packages = [ ];
        uid = 1000;
      };
    }
    # systemSettings.extraLoginUsers: more people who log in here, with userSettings.extraGroups (gamemode.nix adds
    # gamemode; groups other modules give the primary user are NOT copied).
    (lib.listToAttrs (map (u: lib.nameValuePair u.name ({
      isNormalUser = true;
      description = u.description or u.name;
      extraGroups = u.extraGroups or userSettings.extraGroups;
    } // lib.optionalAttrs ((u.uid or null) != null) { inherit (u) uid; })) (systemSettings.extraLoginUsers or [ ])))
  ];

  users.groups.${userSettings.username} = {
    gid = 1000;
  };

  # System packages
  environment.systemPackages = systemSettings.systemPackages;

  # Server environment variable (DEV, TEST, PROD) for applications/docker to detect environment
  environment.sessionVariables.SERVER_ENV = systemSettings.serverEnv;
  environment.variables.SERVER_ENV = systemSettings.serverEnv;

  # I use zsh btw
  environment.shells = with pkgs; [ zsh ];
  users.defaultUserShell = pkgs.zsh;
  programs.zsh.enable = true;

  fonts.fontDir.enable = true;

  services.tailscale.enable = systemSettings.tailscaleEnable or false;

  # Remote control
  services.sunshine = lib.mkIf (systemSettings.sunshineEnable == true) {
    enable = true;
    # Autostart is opt-in and off by default (see systemSettings.sunshineAutoStart
    # in lib/defaults.nix). This covers Plasma 6, GNOME and anything else driven
    # by graphical-session.target; Sway has its own user unit in
    # user/wm/sway/session-systemd.nix, gated on the SAME flag, so there is one
    # switch for every session type.
    #
    # autoStart = false still installs the unit, the capabilities and the udev
    # rules, so `systemctl --user start sunshine` works whenever a stream is
    # actually wanted.
    autoStart = systemSettings.sunshineAutoStart or false;
    capSysAdmin = true;
    openFirewall = true;
  };

  security.pki.certificateFiles = systemSettings.pkiCertificates;

  # Enable swap file
  swapDevices = lib.mkMerge [
    (lib.mkIf (systemSettings.swapFileEnable == true) [
      {
        device = "/swapfile";
        size = systemSettings.swapFileSyzeGB * 1024; # 32GB
      }
    ])
    # mkForce: drops the plain entry install.sh/autodeploy regenerate into hardware-configuration.nix from /proc/swaps
    # (nixos-generate-config emits `{ device = <stable path>; }` for whatever is active, here a by-uuid of the
    # per-boot mapping). NixOS lists the mapping as a swap line in fstab, so systemd-gpt-auto-generator (it skips swap
    # when fstab has one) does not also swapon the raw partition (GPT type "Linux swap" on DESK_A).
    (lib.mkIf ((systemSettings.swapRandomEncryptionDevice or null) != null) (lib.mkForce [
      { device = systemSettings.swapRandomEncryptionDevice; randomEncryption.enable = true; }
    ]))
  ];
  # A random-key swap cannot resume: logind still offered hibernate (CanHibernate=challenge on DESK_A 2026-12-01, EFI,
  # no resume=), the image would land in a mapping whose key is gone at the next boot. The hibernateEnable assertion
  # does not cover logind/Plasma, so turn every hibernate mode off here.
  systemd.sleep.settings.Sleep = lib.mkIf ((systemSettings.swapRandomEncryptionDevice or null) != null) {
    AllowHibernation = "no";
    AllowHybridSleep = "no";
    AllowSuspendThenHibernate = "no";
  };

  # NOTE: this must stay an attrset LITERAL — nix.settings.trusted-users is also
  # set above, and Nix only merges an attribute path with a literal, not with a
  # computed expression (`//` here fails with "attribute already defined").
  nix.settings = {
    download-buffer-size = systemSettings.downloadBufferSize;

    # Build parallelism caps — only applied when the profile asks for them, so
    # machines that want Nix's defaults keep them (see lib/defaults.nix).
    max-jobs = lib.mkIf ((systemSettings.nixMaxJobs or null) != null) systemSettings.nixMaxJobs;
    cores = lib.mkIf ((systemSettings.nixBuildCores or null) != null) systemSettings.nixBuildCores;
  };

  programs.fuse.userAllowOther = systemSettings.fuseAllowOther;

  # It is ok to leave this unchanged for compatibility purposes
  system.stateVersion = systemSettings.systemStateVersion;

}
