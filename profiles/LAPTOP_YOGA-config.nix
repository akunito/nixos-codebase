# LAPTOP_YOGA Profile Configuration (nixosyogaaga)
# Lenovo ThinkPad X380 Yoga, Aga's second laptop.
#
# Inherits ALL of LAPTOP_A (software, services, backups, updates, Plasma power
# management, Claude/Plane setup) so the two machines behave the same and cannot
# drift apart. This file holds ONLY what differs: the hardware, and the machine's
# identity (hostname, IPs, metrics label). A software change for Aga's laptops
# goes into LAPTOP_A-config.nix and reaches both.
#
# Tailnet: 100.64.0.16 (Headscale user Yoga_Aga, in group:family). That IP is
# what NAS_PROD exports workstation_backups to.

let
  laptopA = import ./LAPTOP_A-config.nix;
  # At SDDM (logind acts only there, see LAPTOP_A powerKey): sleep, hibernate after hibernateDelaySec.
  # Hibernate + resume tested OK on YOGA 2026-10-23.
  greeterSleepAction = "suspend-then-hibernate";
in
{
  inherit (laptopA) useRustOverlay userSettings;

  systemSettings = laptopA.systemSettings // {
    # === Identity ===
    hostname = "nixosyogaaga";
    sshAgentSudoOwnKeys = false; # K goes on one host at a time: LAPTOP_A's does not come along
    giteaClientEnable = true; # AINF-505: Gitea host keys in known_hosts (origin = Gitea)
    autoSystemDeployFarmProfile = "LAPTOP_A"; # the farm does not build YOGA (own hardware-config): trust LAPTOP_A's build of the same rev
    envProfile = "LAPTOP_YOGA"; # Environment profile for Claude Code context awareness
    installCommand = "$HOME/.dotfiles/install.sh $HOME/.dotfiles LAPTOP_YOGA -s -u";
    ipAddress = "192.168.8.100"; # ethernet (pfSense DHCP reservation by MAC)
    wifiIpAddress = "192.168.8.101"; # wifi (pfSense DHCP reservation by MAC)
    infraNodeName = "laptop_yoga"; # Prometheus label + deploy announcements

    # === Hardware: ThinkPad X380 Yoga (i5-8250U, Intel UHD 620, Samsung NVMe) ===
    bootMode = "bios";
    grubDevice = "/dev/nvme0n1"; # BIOS boot on NVMe (Samsung MZVLB256HBHQ)
    grubEnableCryptodisk = true; # GRUB must unlock the LUKS disk
    # AINF-483 (2026-10-23): GRUB already asks the passphrase (slot now pbkdf2 250k iterations);
    # the initrd unlocks root + swap with this key (argon2id slot on both), no second prompt.
    # Key created by hand, outside the repo, lives inside the encrypted root.
    initrdLuksKeyFile = "/etc/secrets/initrd/luks.key";
    initrdLuksKeyFileDevices = [ "luks-b0469805-ed03-468a-aa51-a7c3dee6f9c9" "luks-swap" ];
    # AINF-568 (2026-11-22): systemd stage 1 (scripted initrd is removed in 26.11). /luks.key still arrives via
    # boot.initrd.secrets (systemd/initrd-secrets.nix); swap resume from /dev/mapper/luks-swap.
    initrdSystemdEnable = true;
    thinkpadModel = "lenovo-thinkpad-x280"; # no x380-yoga module; X280 is the same generation
    thinkpadConvertible = true; # 2-in-1: auto-rotation in tablet mode
    thunderboltEnable = false; # X380 Yoga has no Thunderbolt 3
    # Measured 2026-09-30 (20LJ, BIOS R0SET47W 1.31, kernel 7.2.8): the EC does not
    # expose fan status — /proc/acpi/ibm/fan and hwmon fan1_input both return
    # ENXIO, although fan_control=Y and pwm1_enable=2 (firmware auto). thinkfan
    # refuses to start ("Fan_control seems disabled") and restart-loops every
    # 30 s. Firmware curve + thermald handle cooling on this model.
    thinkfanEnable = false;
    # AINF-625 (2026-11-30): Fibocom L830-EB WWAN, no SIM. Its USB reset-resume froze user space 44-47 s
    # on every S3 resume (21/21); port disabled on enumeration. BIOS I/O Port Access -> WWAN off should also work (untested).
    usbPortDisableDevices = [ "2cb7:0210" ];
    # AINF-482 (2026-12-07): Intel 8265 BT "Hardware error 0x0c" after every S3 sleep > ~17 h (5/5) held the desktop frozen +2.2 s.
    bluetoothBlockDuringSleep = true;
    # Only the NAS backup share. LAPTOP_A's two DESK Games mounts are dropped:
    # nothing here uses them, and with DESK off (or in Windows) the KDE file
    # picker walks into the automount, waits 15 s per attempt and retries —
    # VS Code's "Open Folder" froze and xdg-desktop-portal-kde dumped core
    # (measured 2026-09-30).
    nfsMounts = builtins.filter (m: m.where == "/mnt/NFS_Backups") laptopA.systemSettings.nfsMounts;
    nfsAutoMounts = builtins.filter (m: m.where == "/mnt/NFS_Backups") laptopA.systemSettings.nfsAutoMounts;
    # No Minecraft here: UHD 620 + i5-8250U cannot run the AkuCraft packs at a
    # playable rate. Aga plays on DESK_A / LAPTOP_A.
    prismLauncherEnable = false;
    # nixTrustAdminUsers = false; # STAGED, after DESK_A passes scripts/tests/nix-untrusted-user-test.sh (run --pre-check here first)
    # LUKS UUID of encrypted swap partition (from: sudo cryptsetup luksDump /dev/nvme0n1p2)
    hibernateSwapLuksUUID = "1fbdeb58-e07a-4c7b-81db-d72067ae12cb";
    powerKey = greeterSleepAction;
    greeterLidSuspendAction = greeterSleepAction;
  };
}
