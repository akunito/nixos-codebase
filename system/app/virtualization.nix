{ config, pkgs, userSettings, systemSettings, lib, ... }:

{

  nixpkgs.overlays = [
    (final: prev: {
      libvirt = prev.libvirt.override {
        enableXen = false;
        enableGlusterfs = false;
        enableIscsi = false;
      };
    })
  ];

  # Virt-manager doc > https://nixos.wiki/wiki/Virt-manager
  # Note there is another virtualization.nix on user folder
  environment.systemPackages = with pkgs; lib.mkIf (userSettings.virtualizationEnable == true) [
    virt-manager
    virt-viewer  # Standalone viewer with better SPICE support
    distrobox
    virtiofsd
    # SPICE client packages for clipboard and display integration
    spice
    spice-gtk
    spice-protocol
    # Windows VirtIO tools (provides virtio-win.iso with VirtIO drivers and SPICE guest tools)
    virtio-win
    # gnome-boxes # VM management
    # dnsmasq # VM networking
    phodav # (optional) Share files with guest VMs
    # Note: spice-vdagent is NOT needed on host - it's a guest daemon
  ];

  programs.virt-manager.enable = lib.mkIf (userSettings.virtualizationEnable == true) true;
  
  # Enable dconf for virt-manager UI settings persistence
  # Safe to duplicate - NixOS merges definitions without error
  # (May already be enabled via system/wm/dbus.nix, but this acts as a safeguard)
  programs.dconf.enable = lib.mkIf (userSettings.virtualizationEnable == true) true;
  virtualisation.libvirtd = lib.mkIf (userSettings.virtualizationEnable == true) {
    # To enable networks check the doc above
    allowedBridges = [
      "nm-bridge"
      "virbr0"
    ];
    enable = true;
    onShutdown = "shutdown";
    # Set timeout for guest shutdown (default is 300s/5min, which can cause hangs)
    # After timeout, guests will be force-stopped
    shutdownTimeout = 10;  # 60 seconds - adjust if you have slow-shutting VMs
    qemu = {
      runAsRoot = false;
      package = pkgs.qemu_kvm;
      vhostUserPackages = [ pkgs.virtiofsd ];
      # Enable TPM emulation (for Windows 11)
      swtpm.enable = true;
      # Note: OVMF (UEFI firmware) is now available by default with QEMU
      # The ovmf.enable option has been removed in recent NixOS versions
    };
  };

  # Ensure libvirt-guests has a bounded stop timeout so shutdown can't hang.
  #
  # Do NOT add `before = [ "libvirtd.service" ]` here: upstream libvirt-guests
  # already ships After=libvirtd.service, so adding Before= creates an ordering
  # cycle ("Found ordering cycle ... Job libvirt-guests.service/start deleted")
  # and systemd resolves it by dropping libvirt-guests entirely — autostarted
  # VMs then never come up. Shutdown ordering is the reverse of start ordering,
  # so the existing After= already guarantees guests stop before libvirtd does.
  systemd.services.libvirt-guests = lib.mkIf (userSettings.virtualizationEnable == true) {
    # Set service timeout to prevent indefinite hanging
    serviceConfig = {
      TimeoutStopSec = 10;  # 10 seconds total timeout (includes shutdownTimeout)
    };
  };

  # virt-secret-init-encryption now writes this key under umask 0077, but keys created by older libvirt
  # stay 0644 (DESK's, 2026-04-15, found 2026-11-17). It is a systemd-creds blob sealed with the root-only
  # host key, still no reason for every user to read it. `z` only adjusts an existing file.
  systemd.tmpfiles.rules = lib.mkIf (userSettings.virtualizationEnable == true) [
    "z /var/lib/libvirt/secrets/secrets-encryption-key 0600 root root -"
  ];

  # Note: These services are for when NixOS runs AS a guest VM, not for managing guest VMs
  # They enable clipboard/resolution syncing when this NixOS system is running inside a VM
  services.qemuGuest.enable = true;
  services.spice-vdagentd.enable = true;  # enable copy and paste when NixOS is a guest

  # libvirtPolkitAuth: the user leaves the libvirtd group. NixOS's libvirtd module answers org.libvirt.unix.manage
  # (qemu:///system read-write; auth_unix_rw = "polkit", socket 0666) with YES for any libvirtd member, and RW libvirt
  # = root (attach a host disk, an <emulator> path...). With the flag that connect costs an admin password instead.
  # kvm stays: /dev/kvm and /dev/vhost-net are 0666 already (DESK_A 2026-12-02), system VMs run as qemu-libvirtd.
  # qemu-libvirtd goes too (audit 2026-12-02): it adds nothing for her VMs (QEMU runs as that user) but gives group
  # access to /run/libvirt/qemu/dbus (drwxrwx--- qemu-libvirtd, verified), per-VM monitor sockets and any host block/USB
  # device libvirt chowns to qemu-libvirtd for passthrough (inferred) — i.e. a VM-mediated path around the prompt.
  users.users.${userSettings.username}.extraGroups = lib.mkIf (userSettings.virtualizationEnable == true)
    (lib.optionals (!userSettings.libvirtPolkitAuth) [ "qemu-libvirtd" "libvirtd" ]);
  # Allow VM management
  users.groups.libvirtd.members = lib.mkIf (!userSettings.libvirtPolkitAuth) [ userSettings.username ];
  users.groups.kvm.members = [ userSettings.username ];

  # mkBefore: 10-nixos.rules runs its rules in order and the first non-NOT_HANDLED result wins, so this precedes the
  # module's libvirtd-group YES (and libvirt's own 50-libvirt.rules, group "libvirt"). Every subject, not only wheel:
  # wheel members type their own password, anyone else a wheel member's (= the action's own auth_admin_keep default).
  # Root (sudo virsh, scripts/win11-vm/vm.py) never reaches the rules. org.libvirt.unix.monitor (virsh -r) stays yes.
  # libvirtd checks once per connection; _KEEP spares a second connect from the same session for ~5 min.
  # org.spice-space.lowlevelusbaccess (spiceUSBRedirection below, enabled whatever virtualizationEnable says): its setuid ACL
  # helper is allow_active=yes, i.e. any process of the seat's user can put a user ACL on ANY /dev/bus/usb node (keyboards
  # included: usbfs reads their reports; AINF-708 audits). AUTH_ADMIN with either flag: USB redirection into a VM still
  # works, one password per device redirected.
  security.polkit.extraConfig = lib.mkMerge [
    (lib.mkIf (userSettings.virtualizationEnable && userSettings.libvirtPolkitAuth) (lib.mkBefore ''
      polkit.addRule(function (action, subject) {
        if (action.id == "org.libvirt.unix.manage") return polkit.Result.AUTH_ADMIN_KEEP;
        return polkit.Result.NOT_HANDLED;
      });
    ''))
    (lib.mkIf (userSettings.libvirtPolkitAuth || (systemSettings.inputHardeningEnable or false)) (lib.mkBefore ''
      polkit.addRule(function (action, subject) {
        if (action.id == "org.spice-space.lowlevelusbaccess") return polkit.Result.AUTH_ADMIN;
        return polkit.Result.NOT_HANDLED;
      });
    ''))
  ];

  # # redirect ports for printer to be tested
  virtualisation.spiceUSBRedirection.enable = true; 

  virtualisation.vmVariant = {
    # following configuration is added only when building VM with build-vm
    virtualisation = {
      memorySize = 6000; # Use 2048MiB memory.
      cores = 4;
      graphics = true;
    };
  };
  
  # # QEMU VM settings
  # # Install QEMU Guest Addition
  # services.qemuGuest.enable = userSettings.qemuGuestAddition;
  # # Spice and clipboard
  # systemd.user.services.spice-vdagent-client = lib.mkIf (userSettings.qemuGuestAddition == true) {
  #   description = "spice-vdagent client";
  #   wantedBy = [ "graphical-session.target" ];
  #   serviceConfig = {
  #     ExecStart = "${pkgs.spice-vdagent}/bin/spice-vdagent -x";
  #     Restart = "on-failure";
  #     RestartSec = "5";
  #   };
  # };
  # systemd.user.services.spice-vdagent-client.enable = lib.mkIf (userSettings.qemuGuestAddition == true) lib.mkDefault true;

  virtualisation.waydroid.enable = true;
}
